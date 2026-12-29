import CryptoKit
import Foundation

/// A time-based one-time password generator (RFC 6238 over RFC 4226's HOTP), for the fixture provider's one item with
/// a code. The real provider gets its codes from the password manager; nothing else in the app computes one.
struct TOTP: Sendable {
    /// The HMAC hash. RFC 6238 defines all three; authenticator apps mostly use SHA-1.
    enum Algorithm: String, Sendable, CaseIterable {
        case sha1 = "SHA1"
        case sha256 = "SHA256"
        case sha512 = "SHA512"
    }

    /// The digit counts a code may have. RFC 4226 needs at least 6; 8 is what RFC 6238's test vectors use.
    static let digitRange = 6...8

    /// The shared secret's bytes (the base32 text decoded).
    let secret: [UInt8]
    let algorithm: Algorithm
    let digits: Int
    /// Seconds per code (RFC 6238's X); codes change at multiples of it since the Unix epoch.
    let period: Int

    /// Nil for an empty secret, a digit count outside `digitRange` or a period that is not positive.
    init?(secret: [UInt8], algorithm: Algorithm = .sha1, digits: Int = 6, period: Int = 30) {
        guard !secret.isEmpty, Self.digitRange.contains(digits), period > 0 else { return nil }
        self.secret = secret
        self.algorithm = algorithm
        self.digits = digits
        self.period = period
    }

    /// The code in effect at `date`, as ASCII digits, zero-padded to `digits`. A date before the epoch counts as the
    /// epoch.
    func code(at date: Date) -> [UInt8] {
        let seconds = max(0, date.timeIntervalSince1970)
        return hotp(counter: UInt64((seconds / Double(period)).rounded(.down)))
    }

    /// RFC 4226's HOTP for one counter value: HMAC over the counter's 8 big-endian bytes, dynamic truncation, then the
    /// low `digits` decimal digits.
    func hotp(counter: UInt64) -> [UInt8] {
        let message = withUnsafeBytes(of: counter.bigEndian) { Data($0) }
        let key = SymmetricKey(data: secret)
        let mac: [UInt8] = switch algorithm {
        case .sha1: Array(HMAC<Insecure.SHA1>.authenticationCode(for: message, using: key))
        case .sha256: Array(HMAC<SHA256>.authenticationCode(for: message, using: key))
        case .sha512: Array(HMAC<SHA512>.authenticationCode(for: message, using: key))
        }
        let offset = Int(mac[mac.count - 1] & 0x0f)
        let truncated = (UInt32(mac[offset] & 0x7f) << 24) | (UInt32(mac[offset + 1]) << 16)
            | (UInt32(mac[offset + 2]) << 8) | UInt32(mac[offset + 3])
        var value = truncated % Self.powerOfTen(digits)
        var code = [UInt8](repeating: UInt8(ascii: "0"), count: digits)
        for index in code.indices.reversed() {
            code[index] = UInt8(ascii: "0") + UInt8(value % 10)
            value /= 10
        }
        return code
    }

    private static func powerOfTen(_ exponent: Int) -> UInt32 {
        (0..<exponent).reduce(1) { result, _ in result * 10 }
    }

    /// Decodes RFC 4648 base32, as authenticator secrets are written: case is ignored, spaces, hyphens and trailing `=`
    /// padding are skipped. Nil for any other character, or for leftover bits that are not zero padding.
    static func base32Decode(_ text: String) -> [UInt8]? {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567".utf8)
        var bytes: [UInt8] = []
        var buffer: UInt32 = 0
        var bits = 0
        var seenPadding = false
        for character in text.uppercased().utf8 {
            if character == UInt8(ascii: " ") || character == UInt8(ascii: "-") { continue }
            if character == UInt8(ascii: "=") {
                seenPadding = true
                continue
            }
            guard !seenPadding, let value = alphabet.firstIndex(of: character) else { return nil }
            buffer = (buffer << 5) | UInt32(value)
            bits += 5
            if bits >= 8 {
                bits -= 8
                bytes.append(UInt8((buffer >> UInt32(bits)) & 0xff))
                buffer &= (1 << UInt32(bits)) - 1
            }
        }
        // Fewer than 5 bits may remain, and they must be zero: anything else is a truncated or mistyped secret.
        guard bits < 5, buffer & ((1 << UInt32(bits)) - 1) == 0 else { return nil }
        return bytes
    }
}
