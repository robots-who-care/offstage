import Foundation

/// The byte formats an agent-owned passkey answer is written in (ofs-0y0.18): base64url for every binary value that
/// crosses into a page, the CTAP2 canonical CBOR of the attestation object and the COSE key, and the "collected client
/// data" JSON the WebAuthn specification fixes byte for byte.
public enum WebAuthnEncoding {
    // MARK: base64url

    private static let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_".utf8)

    /// Base64url without padding (RFC 4648 section 5), as WebAuthn writes every binary value.
    public static func base64URL(_ data: some Collection<UInt8>) -> String {
        let bytes = Array(data)
        var out = [UInt8]()
        out.reserveCapacity((bytes.count + 2) / 3 * 4)
        var index = 0
        while index + 3 <= bytes.count {
            let chunk = UInt32(bytes[index]) << 16 | UInt32(bytes[index + 1]) << 8 | UInt32(bytes[index + 2])
            out += [alphabet[Int(chunk >> 18 & 63)], alphabet[Int(chunk >> 12 & 63)], alphabet[Int(chunk >> 6 & 63)], alphabet[Int(chunk & 63)]]
            index += 3
        }
        switch bytes.count - index {
        case 1:
            let chunk = UInt32(bytes[index]) << 16
            out += [alphabet[Int(chunk >> 18 & 63)], alphabet[Int(chunk >> 12 & 63)]]
        case 2:
            let chunk = UInt32(bytes[index]) << 16 | UInt32(bytes[index + 1]) << 8
            out += [alphabet[Int(chunk >> 18 & 63)], alphabet[Int(chunk >> 12 & 63)], alphabet[Int(chunk >> 6 & 63)]]
        default:
            break
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// The bytes of base64url text, padded or not; nil for any other character or an impossible length. Standard base64's
    /// `+` and `/` are refused, so one value has one spelling.
    public static func data(base64URL text: String) -> Data? {
        var values = [UInt8]()
        values.reserveCapacity(text.utf8.count)
        var sawPadding = false
        for byte in text.utf8 {
            if byte == UInt8(ascii: "=") { sawPadding = true; continue }
            guard !sawPadding else { return nil }
            switch byte {
            case UInt8(ascii: "A")...UInt8(ascii: "Z"): values.append(byte - UInt8(ascii: "A"))
            case UInt8(ascii: "a")...UInt8(ascii: "z"): values.append(byte - UInt8(ascii: "a") + 26)
            case UInt8(ascii: "0")...UInt8(ascii: "9"): values.append(byte - UInt8(ascii: "0") + 52)
            case UInt8(ascii: "-"): values.append(62)
            case UInt8(ascii: "_"): values.append(63)
            default: return nil
            }
        }
        guard values.count % 4 != 1 else { return nil }
        var out = Data()
        out.reserveCapacity(values.count * 3 / 4)
        var index = 0
        while index < values.count {
            let group = values[index..<min(index + 4, values.count)]
            var chunk: UInt32 = 0
            for (offset, value) in group.enumerated() { chunk |= UInt32(value) << (18 - 6 * offset) }
            let byteCount = group.count - 1
            for offset in 0..<byteCount { out.append(UInt8(chunk >> (16 - 8 * offset) & 0xFF)) }
            index += 4
        }
        return out
    }

    // MARK: Collected client data

    /// A string as WebAuthn's `CCDToString` writes it: quoted, with `"` and `\` escaped, every code point below U+0020
    /// as `\u` and four lowercase hex digits, and everything else as UTF-8.
    public static func clientDataString(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x22: out += "\\\""
            case 0x5C: out += "\\\\"
            case 0..<0x20: out += String(format: "\\u%04x", scalar.value)
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }

    /// The `clientDataJSON` bytes, in the specification's order: `type`, `challenge`, `origin`, `crossOrigin`, then
    /// `topOrigin` when the call came from a frame cross-origin with an ancestor.
    public static func clientDataJSON(type: String, challenge: Data, origin: String, crossOrigin: Bool, topOrigin: String?) -> Data {
        var text = "{\"type\":" + clientDataString(type)
        text += ",\"challenge\":" + clientDataString(base64URL(challenge))
        text += ",\"origin\":" + clientDataString(origin)
        text += ",\"crossOrigin\":" + (crossOrigin ? "true" : "false")
        if crossOrigin, let topOrigin { text += ",\"topOrigin\":" + clientDataString(topOrigin) }
        return Data((text + "}").utf8)
    }
}

/// A CBOR value (RFC 8949), only the kinds WebAuthn answers use, encoded the CTAP2 canonical way: shortest heads,
/// definite lengths, and map keys sorted by their encoded bytes, shorter first.
public indirect enum CBORValue: Equatable, Sendable {
    case unsigned(UInt64)
    /// A negative integer, given as its value (`-7` for ES256).
    case negative(Int64)
    case bytes(Data)
    case text(String)
    case array([CBORValue])
    case map([(CBORValue, CBORValue)])

    /// An integer of either sign.
    public static func int(_ value: Int) -> CBORValue {
        value >= 0 ? .unsigned(UInt64(value)) : .negative(Int64(value))
    }

    public static func == (lhs: CBORValue, rhs: CBORValue) -> Bool { lhs.encoded == rhs.encoded }

    /// The encoding.
    public var encoded: Data {
        var out = Data()
        write(into: &out)
        return out
    }

    private func write(into out: inout Data) {
        switch self {
        case .unsigned(let value):
            Self.head(major: 0, value, into: &out)
        case .negative(let value):
            // A negative value n is written as major type 1 with -1 - n.
            Self.head(major: 1, UInt64(-1 - value), into: &out)
        case .bytes(let data):
            Self.head(major: 2, UInt64(data.count), into: &out)
            out.append(data)
        case .text(let text):
            let utf8 = Data(text.utf8)
            Self.head(major: 3, UInt64(utf8.count), into: &out)
            out.append(utf8)
        case .array(let values):
            Self.head(major: 4, UInt64(values.count), into: &out)
            for value in values { value.write(into: &out) }
        case .map(let pairs):
            let sorted = pairs.map { (key: $0.0.encoded, value: $0.1.encoded) }.sorted { a, b in
                a.key.count != b.key.count ? a.key.count < b.key.count : a.key.lexicographicallyPrecedes(b.key)
            }
            Self.head(major: 5, UInt64(sorted.count), into: &out)
            for pair in sorted {
                out.append(pair.key)
                out.append(pair.value)
            }
        }
    }

    private static func head(major: UInt8, _ value: UInt64, into out: inout Data) {
        let type = major << 5
        switch value {
        case 0..<24:
            out.append(type | UInt8(value))
        case 24...0xFF:
            out.append(type | 24)
            out.append(UInt8(value))
        case 0x100...0xFFFF:
            out.append(type | 25)
            out.append(contentsOf: withUnsafeBytes(of: UInt16(value).bigEndian, Array.init))
        case 0x1_0000...0xFFFF_FFFF:
            out.append(type | 26)
            out.append(contentsOf: withUnsafeBytes(of: UInt32(value).bigEndian, Array.init))
        default:
            out.append(type | 27)
            out.append(contentsOf: withUnsafeBytes(of: value.bigEndian, Array.init))
        }
    }
}
