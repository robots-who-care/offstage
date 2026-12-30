import Foundation
import Synchronization
import Testing
@testable import Credentials

/// A provider that answers with its own name: candidates carry it as the title, and it counts its calls.
private final class NamedStandIn: CredentialProvider {
    let name: String
    private let stateValue: CredentialProviderState
    private let calls = Mutex(0)

    init(_ name: String, state: CredentialProviderState = .ready) {
        self.name = name
        stateValue = state
    }

    var callCount: Int { calls.withLock { $0 } }

    func state() -> CredentialProviderState { stateValue }

    func candidates(for origin: CredentialOrigin) async throws(CredentialError) -> [CredentialCandidate] {
        calls.withLock { $0 += 1 }
        return [CredentialCandidate(id: CredentialItemID(rawValue: "\(name)/1"), title: name, websites: [], username: nil, hasOneTimeCode: nil)]
    }

    func resolve(_ request: SecretRequest) async throws(CredentialError) -> SecretValue {
        calls.withLock { $0 += 1 }
        return SecretValue("from-\(name)")
    }

    func oneTimeCode(for item: CredentialItemID, boundTo origin: CredentialOrigin) async throws(CredentialError) -> OneTimeCode {
        calls.withLock { $0 += 1 }
        throw .notFound("\(name) has no code")
    }
}

@Suite("Selectable credential provider")
struct SelectableCredentialProviderTests {
    let origin = CredentialOrigin(scheme: "http", host: "127.0.0.1", port: 18461)!

    @Test("the default answers until another is selected; name, state and every call follow the selection")
    func selection() async throws {
        let first = NamedStandIn("primary", state: .needsApproval("approve it"))
        let second = NamedStandIn("fixture")
        let selectable = SelectableCredentialProvider(default: first, alternatives: [second])
        #expect(selectable.availableNames == ["primary", "fixture"])
        #expect(selectable.name == "primary")
        #expect(selectable.state() == .needsApproval("approve it"))
        #expect(try await selectable.candidates(for: origin).map(\.title) == ["primary"])

        #expect(try selectable.select("fixture") == "primary")
        #expect(selectable.name == "fixture")
        #expect(selectable.selected.name == "fixture")
        #expect(selectable.state() == .ready)
        #expect(try await selectable.candidates(for: origin).map(\.title) == ["fixture"])
        let secret = try await selectable.resolve(SecretRequest(item: CredentialItemID(rawValue: "fixture/1"), field: .password, origin: origin))
        #expect(secret.revealedString() == "from-fixture")
        do {
            _ = try await selectable.oneTimeCode(for: CredentialItemID(rawValue: "fixture/1"), boundTo: origin)
        } catch {
            #expect(error == .notFound("fixture has no code"))
        }
        #expect(first.callCount == 1)
        #expect(second.callCount == 3)

        #expect(try selectable.select("fixture") == "fixture", "selecting the selected one again answers its own name")
        #expect(try selectable.select("primary") == "fixture")
        #expect(selectable.name == "primary")
    }

    @Test("a name the build does not carry is refused, names what it has, and changes nothing")
    func unknownName() throws {
        let selectable = SelectableCredentialProvider(default: NamedStandIn("primary"))
        #expect(selectable.availableNames == ["primary"])
        #expect(throws: CredentialSelectionError.notInThisBuild(name: "fixture", available: ["primary"])) {
            try selectable.select("fixture")
        }
        #expect(selectable.name == "primary")
        #expect(CredentialSelectionError.notInThisBuild(name: "fixture", available: ["primary"]).description
                == "this build has no credential provider named fixture; it has primary")
    }

    @Test("an alternative that repeats a name is dropped, so a name selects one provider")
    func repeatedNames() throws {
        let selectable = SelectableCredentialProvider(default: NamedStandIn("primary"),
                                                      alternatives: [NamedStandIn("primary"), NamedStandIn("fixture"), NamedStandIn("fixture")])
        #expect(selectable.availableNames == ["primary", "fixture"])
        try selectable.select("primary")
        #expect(selectable.providers.count == 2)
    }

    @Test("a search reaches the selected provider whole, the accounts that did not answer included (ofs-o8t)")
    func searchForwards() async throws {
        let partial = PartialSearch()
        let selectable = SelectableCredentialProvider(default: partial)
        let origin = try #require(CredentialOrigin(scheme: "https", host: "example.test", port: nil))
        let search = try await selectable.searchCandidates(for: origin)
        #expect(search == PartialSearch.answer)
        let registering = RegisteringCredentialProvider(selectable) { _, _ in }
        #expect(try await registering.searchCandidates(for: origin) == PartialSearch.answer)
        // A provider with one source answers its plain list through the default search, with nothing unanswered.
        let plain = NamedStandIn("plain")
        #expect(try await plain.searchCandidates(for: origin) == CandidateSearch(candidates: try await plain.candidates(for: origin)))
    }

    @Test("the clock's date defaults to the wall clock")
    func clockDateDefault() {
        let before = Date()
        let date = SystemCredentialClock().currentDate()
        #expect(date >= before && date.timeIntervalSince(before) < 5)
    }
}

/// A provider whose search says one of its accounts did not answer.
private final class PartialSearch: CredentialProvider {
    static let answer = CandidateSearch(
        candidates: [CredentialCandidate(id: CredentialItemID(rawValue: "a1.v.i"), title: "One", websites: [], username: nil, hasOneTimeCode: nil, account: "first")],
        unanswered: [UnansweredAccount(position: 2, label: "second", error: .timedOut("no answer in 60 s"))])
    let name = "partial"
    func state() -> CredentialProviderState { .ready }
    func searchCandidates(for origin: CredentialOrigin) async throws(CredentialError) -> CandidateSearch { Self.answer }
    func candidates(for origin: CredentialOrigin) async throws(CredentialError) -> [CredentialCandidate] { Self.answer.candidates }
    func resolve(_ request: SecretRequest) async throws(CredentialError) -> SecretValue { throw .notFound("none") }
    func oneTimeCode(for item: CredentialItemID, boundTo origin: CredentialOrigin) async throws(CredentialError) -> OneTimeCode {
        throw .notFound("none")
    }
}
