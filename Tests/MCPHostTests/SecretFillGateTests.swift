import Credentials
import Foundation
import MCP
@testable import MCPTools
import OffstageEngine
import Synchronization
import Testing
@testable import MCPHost

/// One secret fill at a time per browser session (ofs-5uz.12, `SecretFillGate`): the gate's rules, and the router's sign_in,
/// fill_totp and fill tool sharing one gate over a scripted engine, with a stand-in provider that holds the first call inside
/// its fill until the test lets it go. A second secret fill in the session is refused at once with `fill_busy`, nothing
/// reaches the engine or the provider for it, another session runs, and the turn comes back when the first call returns.
@Suite("one secret fill at a time per session")
struct SecretFillGateTests {
    private static let origin = "http://127.0.0.1:18461"
    private static let frameOrigin = CredentialOrigin(url: URL(string: origin)!)!
    private static let page = PageEngine.Page(url: URL(string: "\(origin)/login.html")!, title: "Fixture login", text: "fx-login")

    /// A provider whose first resolve waits until `open()`: the first call is then inside its fill, holding the turn.
    final class HoldingProvider: CredentialProvider {
        private let base: SignInToolTests.StandInProvider
        private let release: AsyncStream<Void>
        private let releaser: AsyncStream<Void>.Continuation
        private let calls = Mutex(0)

        init(_ base: SignInToolTests.StandInProvider) {
            self.base = base
            (release, releaser) = AsyncStream<Void>.makeStream()
        }

        /// Resolves asked so far, the held one included.
        var resolves: Int { calls.withLock { $0 } }
        func open() {
            releaser.yield()
            releaser.finish()
        }

        var name: String { base.name }
        func state() -> CredentialProviderState { .ready }
        func candidates(for origin: CredentialOrigin) async throws(CredentialError) -> [CredentialCandidate] {
            try await base.candidates(for: origin)
        }
        func searchCandidates(for origin: CredentialOrigin) async throws(CredentialError) -> CandidateSearch {
            try await base.searchCandidates(for: origin)
        }
        func resolve(_ request: SecretRequest) async throws(CredentialError) -> SecretValue {
            let first = calls.withLock { count in
                count += 1
                return count == 1
            }
            if first { for await _ in release { break } }
            return try await base.resolve(request)
        }
        func oneTimeCode(for item: CredentialItemID, boundTo origin: CredentialOrigin) async throws(CredentialError) -> OneTimeCode {
            try await base.oneTimeCode(for: item, boundTo: origin)
        }
    }

    private struct Rig {
        let engine = PageEngine()
        let provider: HoldingProvider
        let registry: SessionRegistry
        let ledger = AttachmentLedger()
        let router: ToolRouter
        let caller: CallerIdentity
        let other: CallerIdentity

        init() {
            provider = HoldingProvider(SignInToolTests.StandInProvider([SignInToolTests.StandInProvider.Item(
                id: "stand-in/a", title: "Login A", origins: [SecretFillGateTests.frameOrigin], websites: ["\(SecretFillGateTests.origin)/login"],
                username: "fx-fake-user-31", password: "fx-fake-password-7q2w", account: nil)]))
            registry = SessionRegistry(engine: engine, ledger: ledger)
            let first = ledger.attach(.fake(session: "claude-gate-a", reconnect: false))
            caller = CallerIdentity(claudeSessionID: "claude-gate-a", projectDirectory: "/work", connectionID: first.connectionID)
            let second = ledger.attach(.fake(session: "claude-gate-b", reconnect: false))
            other = CallerIdentity(claudeSessionID: "claude-gate-b", projectDirectory: "/work", connectionID: second.connectionID)
            router = ToolRouter.standard(engine: engine, tabs: registry, credentials: provider)
        }

        func call(_ tool: V1Tool, _ arguments: [String: Value] = [:], as caller: CallerIdentity? = nil) async throws -> ToolReply {
            try await router.run(ToolCall(tool: tool, arguments: arguments, caller: caller ?? self.caller))
        }

        /// Waits until the provider has been asked `count` resolves (the first call is then inside its fill).
        func waitForResolves(_ count: Int) async throws {
            for _ in 0..<500 where provider.resolves < count { try await Task.sleep(for: .milliseconds(10)) }
            #expect(provider.resolves >= count, "the provider was asked \(provider.resolves) times, not \(count)")
        }
    }

    private func rig() async throws -> Rig {
        let rig = Rig()
        await rig.engine.serve(Self.page)
        for caller in [rig.caller, rig.other] {
            _ = try await rig.router.run(ToolCall(tool: .navigate, arguments: ["url": .string(Self.page.url.absoluteString)], caller: caller))
        }
        await rig.engine.answerSignInForm(.success(.found(SignInForm(username: "14", password: "15", origin: Self.frameOrigin, isMainFrame: true))))
        return rig
    }

    @Test("the gate: a second turn in the same session is refused naming the holder; another session runs; the turn comes back after")
    func gateRules() async throws {
        let gate = SecretFillGate()
        let (entered, enteredNote) = AsyncStream<Void>.makeStream()
        let (release, releaser) = AsyncStream<Void>.makeStream()
        let first = Task {
            await gate.withTurn(in: SessionID("s1"), tool: "sign_in", tab: TabID("t1")) { () async -> Int in
                enteredNote.yield()
                for await _ in release { break }
                return 1
            }
        }
        for await _ in entered { break }
        #expect(gate.holder(of: SessionID("s1")) == SecretFillGate.Busy(tool: "sign_in", tab: TabID("t1")))
        let refused = await gate.withTurn(in: SessionID("s1"), tool: "fill_totp", tab: TabID("t2")) { 2 }
        #expect(refused == .failure(SecretFillGate.Busy(tool: "sign_in", tab: TabID("t1"))), "\(refused)")
        let elsewhere = await gate.withTurn(in: SessionID("s2"), tool: "fill_totp", tab: TabID("t9")) { 3 }
        #expect(elsewhere == .success(3))
        releaser.yield()
        releaser.finish()
        #expect(await first.value == .success(1))
        #expect(gate.holder(of: SessionID("s1")) == nil, "the turn came back")
        #expect(await gate.withTurn(in: SessionID("s1"), tool: "fill", tab: TabID("t1")) { 4 } == .success(4))

        let busy = SecretFillGate.Busy(tool: "sign_in", tab: TabID("t1")).reply(for: "fill_totp", nothing: "nothing was typed")
        #expect(busy.isError && busy.outcome == "fill_busy: a sign_in call is filling a secret on tab t1 of this session, and secret fills "
            + "run one at a time, so nothing was typed. Call fill_totp again once that call has returned; its reply says where the page is.")
    }

    @Test("while sign_in fills, another sign_in, fill_totp on another tab and a secret fill in that session get fill_busy and reach nothing; a plain fill and another session run; then the turn is free")
    func toolsShareOneTurn() async throws {
        let rig = try await rig()
        let tab = try await rig.registry.resolveTab(for: rig.caller, requested: nil).tab
        // In the order they are used: the plain fill's field, the other session's Enter, then the first call's Enter.
        let filled = ActionOutcome(summary: "filled", route: .spi, textEntry: TextEntryReport(entry: .pasteStyle, verified: true, fieldKind: .input))
        let pressed = ActionOutcome(summary: "pressed", route: .spi)
        await rig.engine.script([PageEngine.ScriptedAction(result: .success(filled)), PageEngine.ScriptedAction(result: .success(pressed)),
                                 PageEngine.ScriptedAction(result: .success(pressed))])
        let first = Task { try await rig.call(.signIn, ["item": "stand-in/a"]) }
        try await rig.waitForResolves(1)
        let fillsBefore = await rig.engine.secretFills.count
        let performsBefore = await rig.engine.performs.count

        let again = try await rig.call(.signIn, ["item": "stand-in/a"])
        #expect(again.isError && again.outcome.hasPrefix("fill_busy: a sign_in call is filling a secret on tab \(tab) of this session")
            && again.outcome.contains("so nothing was filled. Call sign_in again once that call has returned"), "\(again.outcome)")
        let opened = try await rig.call(.tabs, ["action": "new"])
        let second = TabID(String(opened.outcome.prefix { $0 != ":" }))
        let code = try await rig.call(.fillTotp, ["ref": "21", "item": "stand-in/a", "tab": .string(second.rawValue)])
        #expect(code.isError && code.outcome.hasPrefix("fill_busy: a sign_in call is filling a secret on tab \(tab)")
            && code.outcome.contains("so nothing was typed. Call fill_totp again"), "\(code.outcome)")
        let secret = try await rig.call(.fill, ["fields": [["ref": "15", "value": "fx-fake-agent-secret", "secret": true]], "tab": .string(tab.rawValue)])
        #expect(secret.isError && secret.outcome.hasPrefix("fill_busy:") && secret.outcome.contains("Call fill again"), "\(secret.outcome)")
        #expect(await rig.engine.secretFills.count == fillsBefore, "a refused call reached the engine's secret fill")
        #expect(await rig.engine.performs.count == performsBefore, "a refused call sent input")
        #expect(rig.provider.resolves == 1, "a refused call asked the provider")

        let plain = try await rig.call(.fill, ["fields": [["ref": "30", "value": "fx-search"]], "tab": .string(tab.rawValue)])
        #expect(!plain.outcome.hasPrefix("fill_busy:"), "a fill without a secret waits for no turn: \(plain.outcome)")
        let otherSession = try await rig.call(.signIn, ["item": "stand-in/a"], as: rig.other)
        #expect(!otherSession.outcome.hasPrefix("fill_busy:"), "another session has its own turn: \(otherSession.outcome)")

        rig.provider.open()
        let done = try await first.value
        #expect(done.outcome.hasPrefix("Filled the username and the password of the saved login"), "\(done.outcome)")
        let later = try await rig.call(.signIn, ["item": "stand-in/a", "submit": false, "tab": .string(tab.rawValue)])
        #expect(!later.isError && later.outcome.hasPrefix("Filled the username and the password"), "the turn is free again: \(later.outcome)")
    }
}
