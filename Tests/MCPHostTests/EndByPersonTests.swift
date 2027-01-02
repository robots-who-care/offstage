import Foundation
import OffstageEngine
import Testing
@testable import MCPHost
import MCPTools

/// The person's End Session in the status menu (ofs-ml8.9), at the registry: the session ends as `/clear` ends one, and its
/// next call is told the person ended it.
@Suite("Session registry: End Session from the menu")
struct EndByPersonTests {
    @Test("ending unloads the browser and forgets the record; the session's next call is refused with the person's words")
    func endsAndTellsTheAgent() async throws {
        let fixture = RegistryFixture()
        let a = fixture.attach("claude-a")
        let session = try await fixture.registry.engineSession(for: a)
        try await fixture.registry.admit(a)

        #expect(await fixture.registry.endByPerson(claudeSessionID: "claude-a"))
        #expect(await fixture.engine.unloaded == [session])
        #expect(fixture.record("claude-a") == nil)

        let refusal = await #expect(throws: SessionRefusal.self) { try await fixture.registry.admit(a) }
        #expect(refusal?.message == SessionRegistry.endedByPersonMessage)
        #expect(SessionRegistry.endedByPersonMessage.contains("ended this session from Offstage's menu"))
        #expect(SessionRegistry.endedByPersonMessage.contains("/mcp"))
        // Said on every call until it attaches again, not once: the agent may not have read the first.
        await #expect(throws: SessionRefusal.self) { try await fixture.registry.admit(a) }
    }

    @Test("a hello with the same id starts a fresh session and calls go through again")
    func attachingAgainClearsIt() async throws {
        let fixture = RegistryFixture()
        _ = fixture.attach("claude-a")
        #expect(await fixture.registry.endByPerson(claudeSessionID: "claude-a"))
        let again = fixture.attach("claude-a")
        try await fixture.registry.admit(again)
        _ = try await fixture.registry.engineSession(for: again)
    }

    @Test("an unknown session is not ended and not marked; another session and an expired one are told nothing")
    func unknownAndOthers() async throws {
        let fixture = RegistryFixture()
        let b = fixture.attach("claude-b")
        #expect(await fixture.registry.endByPerson(claudeSessionID: "nobody") == false)
        try await fixture.registry.admit(CallerIdentity(claudeSessionID: "nobody", projectDirectory: nil, connectionID: 99))
        try await fixture.registry.admit(b)
        #expect(await fixture.engine.unloaded.isEmpty)
        // An end that is not the person's leaves no mark.
        try await fixture.registry.endKnownSession("claude-b")
        try await fixture.registry.admit(b)
    }

    @Test("a session that kept no saved logins leaves its non-persistent store to the engine's end, and a profile's store stays")
    func endUsesTheEnginesEnd() async throws {
        let fixture = RegistryFixture()
        let a = fixture.attach("claude-a")
        _ = try await fixture.registry.engineSession(for: a)
        #expect(await fixture.registry.endByPerson(claudeSessionID: "claude-a"))
        // The registry's one engine call is `endSession`, which removes a non-persistent store's data (BrowserEngine).
        #expect(await fixture.engine.unloaded.count == 1)
    }
}
