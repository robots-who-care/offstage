import Foundation
import OffstageEngine
import Testing
@testable import MCPHost

/// The registry side of the dev hooks behind `offstage-mcp --dev-store` and `--dev-end-session`
/// (the cookie end-to-end check, ofs-1t4.22).
@Suite("Session registry: dev store and end hooks")
struct SessionRegistryDevHookTests {
    @Test("a dev store makes the session's browser persistent on that store; others keep the profile's storage")
    func devStore() async throws {
        let fixture = RegistryFixture()
        let store = UUID()
        let a = fixture.attach("claude-a")
        let b = fixture.attach("claude-b")
        try await fixture.registry.useDevStore(store, forClaudeSession: "claude-a")
        _ = try await fixture.registry.engineSession(for: a)
        _ = try await fixture.registry.engineSession(for: b)
        #expect(await fixture.engine.createdOptions == [SessionOptions(storage: .persistent(profile: store)), SessionOptions(storage: .ephemeral)])
        #expect(fixture.record("claude-a")?.isPersistent == true)
        #expect(fixture.record("claude-b")?.isPersistent == false)
    }

    @Test("a dev store is refused for an unknown session and for one that already has a browser")
    func devStoreRefusals() async throws {
        let fixture = RegistryFixture()
        await #expect(throws: SessionRegistryError.unknownSession("nobody")) {
            try await fixture.registry.useDevStore(UUID(), forClaudeSession: "nobody")
        }
        let a = fixture.attach("claude-a")
        _ = try await fixture.registry.engineSession(for: a)
        await #expect(throws: SessionRegistryError.self) {
            try await fixture.registry.useDevStore(UUID(), forClaudeSession: "claude-a")
        }
        #expect(await fixture.engine.createdOptions == [SessionOptions(storage: .ephemeral)])
    }

    @Test("ending a known session unloads its browser and forgets the dev store; the same id starts fresh")
    func endKnownSession() async throws {
        let fixture = RegistryFixture()
        let a = fixture.attach("claude-a")
        try await fixture.registry.useDevStore(UUID(), forClaudeSession: "claude-a")
        let session = try await fixture.registry.engineSession(for: a)
        try await fixture.registry.endKnownSession("claude-a")
        #expect(await fixture.engine.unloaded == [session])
        #expect(fixture.record("claude-a") == nil)

        let again = fixture.attach("claude-a")
        _ = try await fixture.registry.engineSession(for: again)
        #expect(await fixture.engine.createdOptions.last == SessionOptions(storage: .ephemeral))
    }

    @Test("ending an unknown session is an error and unloads nothing")
    func endUnknown() async {
        let fixture = RegistryFixture()
        await #expect(throws: SessionRegistryError.unknownSession("nobody")) {
            try await fixture.registry.endKnownSession("nobody")
        }
        #expect(await fixture.engine.unloaded.isEmpty)
    }

    @Test("a dev input route pin waits for the browser, is applied when it is created, then applies at once; auto clears it; ending forgets it")
    func devInputRoute() async throws {
        let fixture = RegistryFixture()
        let pin = InputRoutePin(route: .nsevent, missing: ["_performInteraction:"])
        await #expect(throws: SessionRegistryError.unknownSession("nobody")) {
            try await fixture.registry.pinDevInputRoute(pin, forClaudeSession: "nobody")
        }
        let a = fixture.attach("claude-a")
        let b = fixture.attach("claude-b")
        #expect(try await fixture.registry.pinDevInputRoute(pin, forClaudeSession: "claude-a") == false, "no browser yet")
        #expect(await fixture.registry.devInputPin(ofClaudeSession: "claude-a") == pin)
        let session = try await fixture.registry.engineSession(for: a)
        let other = try await fixture.registry.engineSession(for: b)
        #expect(await fixture.engine.inputPins == [session: pin], "applied at creation, to that session alone")
        _ = other

        let script = InputRoutePin(route: .script, missing: [])
        #expect(try await fixture.registry.pinDevInputRoute(script, forClaudeSession: "claude-a") == true, "applied at once")
        #expect(await fixture.engine.inputPins == [session: script])
        #expect(try await fixture.registry.pinDevInputRoute(InputRoutePin(route: nil, missing: []), forClaudeSession: "claude-a"))
        #expect(await fixture.engine.inputPins.isEmpty)
        #expect(await fixture.registry.devInputPin(ofClaudeSession: "claude-a") == nil)

        try await fixture.registry.pinDevInputRoute(pin, forClaudeSession: "claude-b")
        try await fixture.registry.endKnownSession("claude-b")
        #expect(await fixture.registry.devInputPin(ofClaudeSession: "claude-b") == nil)
    }

    @Test("a dev pin's faults reach the engine with it, at once and at browser creation; a pin with only faults is not the default (ofs-57v.10)")
    func devInputRouteFaults() async throws {
        let fixture = RegistryFixture()
        let faulty = InputRoutePin(route: .spi, missing: [], faults: [.wholeTextKeyPress])
        #expect(!InputRoutePin(route: nil, missing: [], faults: [.wholeTextKeyPress]).isDefault)
        let a = fixture.attach("claude-a")
        #expect(try await fixture.registry.pinDevInputRoute(faulty, forClaudeSession: "claude-a") == false, "no browser yet")
        let session = try await fixture.registry.engineSession(for: a)
        #expect(await fixture.engine.inputPins[session]?.faults == [.wholeTextKeyPress], "applied at creation with its faults")
        let plain = InputRoutePin(route: .spi, missing: [])
        #expect(try await fixture.registry.pinDevInputRoute(plain, forClaudeSession: "claude-a") == true)
        #expect(await fixture.engine.inputPins[session] == plain, "a later pin without faults drops them")
    }
}
