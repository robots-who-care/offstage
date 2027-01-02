import Credentials
import Foundation
import OffstageEngine
import Testing
@testable import WebKitEngine

/// What a page reads when a passkey request is refused (ofs-wgr): the generic `NotAllowedError` text for every refusal,
/// so a site learns nothing about the screen lock, the person's answer or the store.
@MainActor
@Suite("Passkey refusal messages", .registryIsolated, .timeLimit(.hangBackstop))
struct PasskeyRefusalMessageTests {
    nonisolated static let reasons = [
        PasskeyAuthenticator.lockedMessage,
        "The passkey request was not approved.",
        "The passkey request timed out waiting for approval.",
        "The passkey request was refused because agents are paused.",
        "The passkey store is read-only.",
        "The passkey store is unavailable: the Keychain refused.",
        "Offstage holds no passkey for example.com that this request allows.",
    ]

    @Test("Every refusal, create or get, reaches the page as the generic NotAllowedError text", arguments: reasons)
    func generic(reason: String) {
        let reply = PasskeyBridge.reply(PasskeyError.notAllowed(reason))
        #expect(reply["ok"] as? Bool == false)
        #expect(reply["name"] as? String == "NotAllowedError")
        #expect(reply["message"] as? String == PasskeyBridge.genericNotAllowedMessage)
        #expect(!PasskeyBridge.json(reply).contains("locked"))
    }

    @Test("The error keeps its reason for the agent's reply and the log")
    func reasonKept() {
        #expect(PasskeyError.notAllowed(PasskeyAuthenticator.lockedMessage).message == PasskeyAuthenticator.lockedMessage)
    }

    @Test("Other error names keep their own messages")
    func others() {
        #expect(PasskeyBridge.reply(PasskeyError.aborted)["message"] as? String == "The operation was aborted.")
        #expect(PasskeyBridge.reply(PasskeyError.invalidOptions("bad"))["message"] as? String == "bad")
    }

    @Test("The log and the agent's notice name a category with no site: the observer's outcome, else the bridge's reason, else the authenticator's refusal before anybody was asked")
    func categories() {
        let site = PasskeyError.notAllowed("Offstage holds no passkey for bank.example that this request allows.")
        #expect(PasskeyBridge.refusalReason(site, decidedHere: nil, heard: .noPasskey) == .noPasskey)
        #expect(PasskeyBridge.refusalReason(.notAllowed("The passkey request was not approved."), decidedHere: nil, heard: .denied) == .denied)
        #expect(PasskeyBridge.refusalReason(.notAllowed(PasskeyAuthenticator.lockedMessage), decidedHere: nil, heard: .locked) == .locked)
        let frame = PasskeyError.notAllowed("The calling frame's origin is opaque or not its address's (https://bank.example).")
        #expect(PasskeyBridge.refusalReason(frame, decidedHere: .frameOrigin, heard: nil) == .frameOrigin)
        #expect(PasskeyBridge.refusalReason(.notAllowed("x"), decidedHere: .framePolicy, heard: nil) == .framePolicy)
        #expect(PasskeyBridge.refusalReason(.notAllowed("x"), decidedHere: .noActivation, heard: nil) == .noActivation)
        // The authenticator refused before it told the observer anything.
        #expect(PasskeyBridge.refusalReason(.notAllowed(PasskeyAuthenticator.lockedMessage), decidedHere: nil, heard: nil) == .locked)
        #expect(PasskeyBridge.refusalReason(.notAllowed(PasskeyAuthenticator.noSecurityKeyMessage), decidedHere: nil, heard: nil) == .noSecurityKey)
        #expect(PasskeyBridge.refusalReason(.notAllowed("The passkey store is unavailable: the Keychain refused."), decidedHere: nil, heard: nil) == .failed)
        for result in [PasskeyNotice.Result.frameOrigin, .framePolicy, .noActivation, .noSecurityKey, .unreadable, .locked, .failed] {
            #expect(!result.rawValue.contains("."), "a category, never a site: \(result.rawValue)")
        }
    }

    @Test("The shim's two script halves refuse with the same generic text and keep none of Offstage's reasons")
    func scripts() throws {
        let literal = try #require(PasskeyShim.notAllowedLiteral.data(using: .utf8))
        #expect(try JSONSerialization.jsonObject(with: literal, options: .fragmentsAllowed) as? String == PasskeyBridge.genericNotAllowedMessage)
        #expect(!PasskeyBridge.genericNotAllowedMessage.contains("\"") && !PasskeyBridge.genericNotAllowedMessage.contains("\\"))
        for source in [PasskeyShim.pageSource, PasskeyShim.worldSource] {
            #expect(!source.contains("__OFFSTAGE_PASSKEY_NOT_ALLOWED__"))
            #expect(source.contains(PasskeyBridge.genericNotAllowedMessage))
            for reason in ["conditionally", "could not take the passkey request", "too large", "could not describe", "gave no answer",
                           "could not answer"] {
                #expect(!source.contains(reason), "\(reason)")
            }
        }
        #expect(PasskeyBridge.json(PasskeyBridge.reply(.notAllowed(PasskeyAuthenticator.lockedMessage))).contains("timed out or was not allowed"))
    }
}
