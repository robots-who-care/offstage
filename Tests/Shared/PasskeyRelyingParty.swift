import CryptoKit
import Credentials
import Foundation

// One source file, linked into CredentialsTests and WebKitEngineTests (symlinks to Tests/Shared), as RegistryIsolation.swift
// is: a relying party's checks of an agent-owned passkey answer (ofs-0y0.18), written apart from Offstage's authenticator
// so the two can disagree.

// MARK: A relying party's checks

/// What a relying party server does with an answer, written apart from the authenticator (its own CBOR reader, CryptoKit
/// for the key and signature), so the two can disagree.
enum TestRelyingParty {
    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    struct Registration {
        let credentialID: Data
        let publicKey: P256.Signing.PublicKey
        let flags: UInt8
        let signCount: UInt32
    }

    /// The client data's members.
    static func clientData(_ json: Data) throws -> [String: Any] {
        guard let fields = try JSONSerialization.jsonObject(with: json) as? [String: Any] else { throw Failure("client data is not an object") }
        return fields
    }

    static func checkClientData(_ json: Data, type: String, challenge: Data, origin: String) throws {
        let fields = try clientData(json)
        guard fields["type"] as? String == type else { throw Failure("type \(fields["type"] ?? "nil")") }
        guard fields["challenge"] as? String == challenge.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "") else { throw Failure("challenge") }
        guard fields["origin"] as? String == origin else { throw Failure("origin \(fields["origin"] ?? "nil")") }
    }

    static func verifyRegistration(_ registration: PasskeyRegistration, rpID: String, challenge: Data, origin: String) throws -> Registration {
        try checkClientData(registration.clientDataJSON, type: "webauthn.create", challenge: challenge, origin: origin)
        return try verifyAttestation(registration.attestationObject, credentialID: registration.credentialID, rpID: rpID,
                                     publicKeyDER: registration.publicKeyDER)
    }

    static func verifyAttestation(_ attestationObject: Data, credentialID: Data, rpID: String, publicKeyDER: Data) throws -> Registration {
        let object = try TestCBOR.read(attestationObject)
        guard object["fmt"] == .text("none") else { throw Failure("fmt") }
        guard object["attStmt"] == .map([]) else { throw Failure("attStmt") }
        guard case .bytes(let authData)? = object["authData"] else { throw Failure("authData") }
        let bytes = [UInt8](authData)
        guard bytes.count > 55 else { throw Failure("authData too short") }
        guard Data(bytes[0..<32]) == Data(SHA256.hash(data: Data(rpID.utf8))) else { throw Failure("rpIdHash") }
        let flags = bytes[32]
        guard flags & 0x01 != 0, flags & 0x40 != 0 else { throw Failure("flags \(flags)") }
        let signCount = bytes[33..<37].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        guard bytes[37..<53].allSatisfy({ $0 == 0 }) else { throw Failure("AAGUID") }
        let length = Int(bytes[53]) << 8 | Int(bytes[54])
        guard Data(bytes[55..<(55 + length)]) == credentialID else { throw Failure("credential ID") }
        let key = try TestCBOR.read(Data(bytes[(55 + length)...]))
        guard key[.int(1)] == .int(2), key[.int(3)] == .int(-7), key[.int(-1)] == .int(1),
              case .bytes(let x)? = key[.int(-2)], case .bytes(let y)? = key[.int(-3)], x.count == 32, y.count == 32 else {
            throw Failure("COSE key")
        }
        let publicKey = try P256.Signing.PublicKey(rawRepresentation: x + y)
        guard publicKey.derRepresentation == publicKeyDER else { throw Failure("getPublicKey differs from the COSE key") }
        return Registration(credentialID: credentialID, publicKey: publicKey, flags: flags, signCount: signCount)
    }

    /// Checks an assertion and returns its sign count.
    @discardableResult
    static func verifyAssertion(_ assertion: PasskeyAssertion, publicKey: P256.Signing.PublicKey, rpID: String, challenge: Data,
                                origin: String) throws -> UInt32 {
        try verifyAssertion(clientDataJSON: assertion.clientDataJSON, authenticatorData: assertion.authenticatorData,
                            signature: assertion.signature, publicKey: publicKey, rpID: rpID, challenge: challenge, origin: origin)
    }

    @discardableResult
    static func verifyAssertion(clientDataJSON: Data, authenticatorData: Data, signature: Data, publicKey: P256.Signing.PublicKey,
                                rpID: String, challenge: Data, origin: String) throws -> UInt32 {
        try checkClientData(clientDataJSON, type: "webauthn.get", challenge: challenge, origin: origin)
        let bytes = [UInt8](authenticatorData)
        guard bytes.count == 37 else { throw Failure("authenticator data length \(bytes.count)") }
        guard Data(bytes[0..<32]) == Data(SHA256.hash(data: Data(rpID.utf8))) else { throw Failure("rpIdHash") }
        guard bytes[32] & 0x01 != 0, bytes[32] & 0x40 == 0 else { throw Failure("flags") }
        let parsed = try P256.Signing.ECDSASignature(derRepresentation: signature)
        guard publicKey.isValidSignature(parsed, for: authenticatorData + Data(SHA256.hash(data: clientDataJSON))) else {
            throw Failure("signature does not verify")
        }
        return bytes[33..<37].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
    }
}

/// A CBOR reader for the tests: definite lengths, the kinds WebAuthn uses.
enum TestCBOR {
    indirect enum Value: Equatable {
        case int(Int)
        case bytes(Data)
        case text(String)
        case array([Value])
        case map([(Value, Value)])

        static func == (lhs: Value, rhs: Value) -> Bool {
            switch (lhs, rhs) {
            case (.int(let a), .int(let b)): a == b
            case (.bytes(let a), .bytes(let b)): a == b
            case (.text(let a), .text(let b)): a == b
            case (.array(let a), .array(let b)): a == b
            case (.map(let a), .map(let b)): a.count == b.count && zip(a, b).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
            default: false
            }
        }

        subscript(key: Value) -> Value? {
            guard case .map(let pairs) = self else { return nil }
            return pairs.first { $0.0 == key }?.1
        }

        subscript(key: String) -> Value? { self[.text(key)] }

        var mapKeys: [Value] {
            guard case .map(let pairs) = self else { return [] }
            return pairs.map(\.0)
        }
    }

    struct Malformed: Error {}

    static func read(_ data: Data) throws -> Value {
        var bytes = [UInt8](data)[...]
        let value = try next(&bytes)
        guard bytes.isEmpty else { throw Malformed() }
        return value
    }

    private static func next(_ bytes: inout ArraySlice<UInt8>) throws -> Value {
        guard let first = bytes.popFirst() else { throw Malformed() }
        let major = first >> 5
        let info = first & 0x1F
        let argument: Int
        switch info {
        case 0..<24: argument = Int(info)
        case 24, 25, 26, 27:
            let count = 1 << Int(info - 24)
            guard bytes.count >= count else { throw Malformed() }
            argument = bytes.prefix(count).reduce(0) { $0 << 8 | Int($1) }
            bytes = bytes.dropFirst(count)
        default: throw Malformed()
        }
        switch major {
        case 0: return .int(argument)
        case 1: return .int(-1 - argument)
        case 2, 3:
            guard bytes.count >= argument else { throw Malformed() }
            let payload = Data(bytes.prefix(argument))
            bytes = bytes.dropFirst(argument)
            return major == 2 ? .bytes(payload) : .text(String(decoding: payload, as: UTF8.self))
        case 4: return .array(try (0..<argument).map { _ in try next(&bytes) })
        case 5: return .map(try (0..<argument).map { _ in (try next(&bytes), try next(&bytes)) })
        default: throw Malformed()
        }
    }
}
