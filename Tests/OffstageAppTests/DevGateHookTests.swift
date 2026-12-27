import Foundation
import OffstageEngine
import SPIGuard
import Testing

@testable import Offstage

@MainActor
@Suite("Dev gate hook")
struct DevGateHookTests {
    private func makeFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("gate-hook-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    @Test("a relative path is refused")
    func relativePath() {
        #expect(throws: DevGateHook.Refusal.notAbsolutePath("gate.dylib")) {
            try DevGateHook.validate(dylibPath: "gate.dylib", team: "TEAM123456")
        }
    }

    @Test("a missing file, a folder and a symbolic link are refused")
    func notRegularFile() throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let target = folder.appendingPathComponent("real.dylib")
        try Data("x".utf8).write(to: target)
        let link = folder.appendingPathComponent("link.dylib")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        for path in [folder.appendingPathComponent("missing.dylib").path, folder.path, link.path] {
            #expect(throws: DevGateHook.Refusal.notRegularFile(path)) {
                try DevGateHook.validate(dylibPath: path, team: "TEAM123456")
            }
        }
    }

    @Test("a file other users can write is refused")
    func writableByOthers() throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("gate.dylib")
        try Data("x".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o666], ofItemAtPath: file.path)
        #expect(throws: DevGateHook.Refusal.unsafeOwnerOrMode(file.path)) {
            try DevGateHook.validate(dylibPath: file.path, team: "TEAM123456")
        }
    }

    @Test("without a signing team nothing loads, and an unsigned file is never accepted")
    func signatureRequired() throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("gate.dylib")
        try Data("not a dylib".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        #expect(throws: DevGateHook.Refusal.noTeam) {
            try DevGateHook.validate(dylibPath: file.path, team: nil)
        }
        #expect(throws: DevGateHook.Refusal.notSignedByOurTeam(file.path)) {
            try DevGateHook.validate(dylibPath: file.path, team: "TEAM123456")
        }
    }

    @Test("a request that is not the expected JSON is answered with an error and starts nothing")
    func badRequest() {
        let hook = DevGateHook()
        let reply = hook.start(requestJSON: "{\"dylib\": 3}")
        #expect(reply.contains("\"error\""))
        #expect(hook.state == .idle)
        #expect(hook.statusJSON().contains("\"idle\""))
    }

    @Test("spiDisable is optional: a request without it decodes with none, a red-proof request carries its list (ofs-vhe.21)")
    func spiDisableField() throws {
        let plain = try JSONDecoder().decode(DevGateHook.Request.self, from: Data(#"{"dylib":"/g.dylib","arguments":["--quick"]}"#.utf8))
        #expect(plain == DevGateHook.Request(dylib: "/g.dylib", arguments: ["--quick"]))
        #expect(plain.spiDisable == nil)
        let red = try JSONDecoder().decode(DevGateHook.Request.self,
                                           from: Data(#"{"dylib":"/g.dylib","arguments":[],"spiDisable":["_performInteraction:"]}"#.utf8))
        #expect(red.spiDisable == ["_performInteraction:"])
    }
}

/// The product link's own logic (ofs-vhe.21), without a gate run: request checks, JSON conversion, error kinds, and that the
/// red proof's disable list reaches only the run's engine.
@MainActor
@Suite("Dev gate product")
struct DevGateProductTests {
    private func reply(_ product: DevGateProduct, _ request: String) async throws -> [String: Any] {
        let text = await product.answer(request)
        return try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    @Test("a request that is not a JSON object with an op, an unknown op, and a page outside loopback are refused with an error")
    func refusals() async throws {
        let product = DevGateProduct(spiDisable: [])
        #expect(try await reply(product, "not json")["error"] as? String == "the request is not a JSON object with an op")
        #expect(try await reply(product, #"{"op":"teleport"}"#)["error"] as? String == "unknown op teleport")
        let outside = try await reply(product, #"{"op":"open","hosting":"hidden","url":"https://example.com/"}"#)
        #expect((outside["error"] as? String)?.contains("loopback") == true)
        #expect(outside["errorKind"] as? String == "badRequest")
        #expect(try await reply(product, #"{"op":"open","hosting":"fullscreen","url":"http://127.0.0.1:1/"}"#)["error"] != nil)
    }

    @Test("the red proof's list is the run engine's only: facts report the interaction features missing, the registry is unchanged")
    func disableListStaysInTheRun() async throws {
        let before = SPIRegistry.isUsable(.interactionClick)
        let red = try await reply(DevGateProduct(spiDisable: ["_performInteraction:"]), #"{"op":"facts"}"#)
        let features = try #require(red["interactionFeatures"] as? [String: Bool])
        #expect(features == ["input.interaction.click": false, "input.interaction.key-press": false, "input.interaction.by-node": false])
        #expect(red["spiDisable"] as? [String] == ["_performInteraction:"])
        #expect(red["driver"] as? String == "production")
        #expect(SPIRegistry.isUsable(.interactionClick) == before)
        let green = try await reply(DevGateProduct(spiDisable: []), #"{"op":"facts"}"#)
        #expect((green["interactionFeatures"] as? [String: Bool])?["input.interaction.click"] == before)
    }

    @Test("facts report the injection scope's counts and nothing about an active-app override, which is not installed (ofs-5uz.27)")
    func scopeFacts() async throws {
        let facts = try await reply(DevGateProduct(spiDisable: []), #"{"op":"facts"}"#)
        let scope = try #require(facts["injectionScope"] as? [String: Any])
        #expect(Set(scope.keys) == ["scope", "spansOpened", "spansRefused", "revealedSessions"])
    }

    @Test("script values keep booleans apart from numbers, both ways")
    func scriptValues() throws {
        let parsed = try #require(try JSONSerialization.jsonObject(with: Data(#"{"a":true,"b":1,"c":[0,false],"d":"x","e":null}"#.utf8)) as? [String: Any])
        let value = DevGateProduct.scriptValue(parsed)
        #expect(value == .object(["a": .bool(true), "b": .number(1), "c": .array([.number(0), .bool(false)]), "d": .string("x"), "e": .null]))
        let back = try #require(DevGateProduct.json(value) as? [String: Any])
        #expect(DevGateProduct.encode(back) == #"{"a":true,"b":1,"c":[0,false],"d":"x","e":null}"#)
    }

    @Test("an engine error's kind names its case and gap or check, without its text")
    func errorKinds() {
        #expect(DevGateProduct.kind(of: .capabilityUnavailable("no route", gap: .noInputRoute)) == "capabilityUnavailable(noInputRoute)")
        #expect(DevGateProduct.kind(of: .scriptFailed("boom")) == "scriptFailed")
        #expect(DevGateProduct.milliseconds(.milliseconds(1250)) == 1250)
    }
}
