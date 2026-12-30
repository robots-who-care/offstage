import Darwin
import Foundation

/// A host as the origin matcher compares it (ofs-57v.4): an IPv4 address, an IPv6 address or a domain name, each in
/// one canonical spelling, so two spellings of one host compare equal and a lookalike never does.
///
/// - **Domain names** are ASCII: a Unicode name is converted to its punycode (IDNA) form by Foundation's URL support
///   (`URLComponents.encodedHost`, UTS 46 nontransitional processing, as WebKit and the URL Standard use), so
///   `bücher.de` is `xn--bcher-kva.de` and a Cyrillic `аpple.com` is `xn--pple-43d.com`, never `apple.com`. Then the
///   name is lowercased and one trailing dot is dropped. Every label must be 1 to 63 letters, digits, `-` or `_`, and
///   the name at most 253 characters; anything else (an empty label, a space, `*`, `%`, `/`) is not a host.
/// - **IPv4 addresses** are read as the URL Standard reads them, so `127.1`, `0x7f.0.0.1` and `2130706433` are all
///   `127.0.0.1` (WebKit reports a frame's address that way). A name whose last label is a number but that is not a
///   valid address, such as `1.2.3.4.5` or `example.123`, is not a host, as it is not in a URL.
/// - **IPv6 addresses**, with or without brackets, are written as `inet_ntop(3)` writes them (`0:0:0:0:0:0:0:1` is
///   `::1`). A zone (`fe80::1%en0`) is not a host.
enum HostName: Hashable, Sendable, CustomStringConvertible {
    /// A dotted-quad address.
    case ipv4(String)
    /// An address as `inet_ntop` writes it, without brackets.
    case ipv6(String)
    /// An ASCII (punycode) domain name, lowercase, without a trailing dot.
    case domain(String)

    /// The canonical host for `text`, or nil when `text` is not a host a frame can have.
    init?(_ text: String) {
        if text.hasPrefix("["), text.hasSuffix("]") {
            guard let address = Self.ipv6(String(text.dropFirst().dropLast())) else { return nil }
            self = .ipv6(address)
            return
        }
        if text.contains(":") {
            guard let address = Self.ipv6(text) else { return nil }
            self = .ipv6(address)
            return
        }
        // The trailing dot goes after the conversion, which maps an ideographic full stop (U+3002) and its kin to a dot.
        guard !text.isEmpty, var ascii = Self.asciiDomain(text) else { return nil }
        if ascii.hasSuffix(".") { ascii.removeLast() }
        guard !ascii.isEmpty else { return nil }
        if Self.endsInANumber(ascii) {
            guard let address = Self.ipv4(ascii) else { return nil }
            self = .ipv4(address)
            return
        }
        guard Self.isValidDomain(ascii) else { return nil }
        self = .domain(ascii)
    }

    /// The canonical spelling.
    var text: String {
        switch self {
        case .ipv4(let text), .ipv6(let text), .domain(let text): text
        }
    }

    var description: String { text }

    /// True for hosts that never leave the Mac: `localhost`, 127.0.0.0/8 and `::1`.
    var isLoopback: Bool {
        switch self {
        case .domain(let name): name == "localhost"
        case .ipv4(let address): address.hasPrefix("127.")
        case .ipv6(let address): address == "::1"
        }
    }

    /// True for an IPv4 or IPv6 address.
    var isAddress: Bool {
        if case .domain = self { false } else { true }
    }

    /// True for a domain name with one label (`localhost`, `intranet`).
    var isSingleLabel: Bool {
        if case .domain(let name) = self { !name.contains(".") } else { false }
    }

    /// True for a multicast DNS name (`printer.local`), which no registry assigns.
    var isLocal: Bool {
        if case .domain(let name) = self { name.hasSuffix(".local") } else { false }
    }

    // MARK: Domain names

    /// The ASCII form of a domain name: lowercased ASCII as it is, or the IDNA conversion of a Unicode name. Nil when
    /// the conversion fails (Foundation then falls back to percent-encoding, which no host has).
    static func asciiDomain(_ text: String) -> String? {
        if text.utf8.allSatisfy({ $0 < 0x80 }) { return text.lowercased() }
        var components = URLComponents()
        components.host = text
        guard let encoded = components.encodedHost, !encoded.isEmpty, encoded.utf8.allSatisfy({ $0 < 0x80 }),
              !encoded.contains("%") else { return nil }
        return encoded.lowercased()
    }

    /// Whether an ASCII name's labels are all 1 to 63 lowercase letters, digits, `-` or `_`, in at most 253
    /// characters.
    static func isValidDomain(_ name: String) -> Bool {
        guard name.utf8.count <= 253 else { return false }
        return name.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
            (1...63).contains(label.utf8.count) && label.utf8.allSatisfy { byte in
                (byte >= 0x61 && byte <= 0x7A) || (byte >= 0x30 && byte <= 0x39) || byte == 0x2D || byte == 0x5F
            }
        }
    }

    // MARK: IPv4

    /// The URL Standard's "ends in a number" test: the last label is all digits, or `0x` and hex digits.
    static func endsInANumber(_ name: String) -> Bool {
        guard let last = name.split(separator: ".", omittingEmptySubsequences: false).last, !last.isEmpty else { return false }
        if last.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) { return true }
        return ipv4Number(last) != nil
    }

    /// The URL Standard's IPv4 parser, written back as a dotted quad; nil when the name is not an address.
    static func ipv4(_ name: String) -> String? {
        let parts = name.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...4).contains(parts.count) else { return nil }
        var numbers: [UInt64] = []
        for part in parts {
            guard let number = ipv4Number(part) else { return nil }
            numbers.append(number)
        }
        guard numbers.dropLast().allSatisfy({ $0 <= 255 }) else { return nil }
        let last = numbers[numbers.count - 1]
        guard last < (UInt64(1) << (8 * UInt64(5 - numbers.count))) else { return nil }
        var address = last
        for (index, number) in numbers.dropLast().enumerated() {
            address += number << (8 * UInt64(3 - index))
        }
        return (0..<4).map { String((address >> (8 * UInt64(3 - $0))) & 0xFF) }.joined(separator: ".")
    }

    /// One part of an IPv4 address: decimal, hexadecimal after `0x`, or octal after a leading `0`. Nil for anything
    /// else, or a value past 2^32.
    static func ipv4Number(_ part: Substring) -> UInt64? {
        guard !part.isEmpty else { return nil }
        var digits = part
        var radix: UInt64 = 10
        if digits.count >= 2, digits.hasPrefix("0x") || digits.hasPrefix("0X") {
            digits = digits.dropFirst(2)
            radix = 16
        } else if digits.count >= 2, digits.hasPrefix("0") {
            digits = digits.dropFirst()
            radix = 8
        }
        if digits.isEmpty { return 0 }
        var value: UInt64 = 0
        for character in digits {
            guard let digit = character.hexDigitValue, UInt64(digit) < radix else { return nil }
            value = value * radix + UInt64(digit)
            guard value <= UInt64(UInt32.max) else { return nil }
        }
        return value
    }

    // MARK: IPv6

    /// An IPv6 address as `inet_ntop` writes it; nil when `text` has anything but hex digits, colons and dots, or
    /// `inet_pton` does not read it as one. (macOS's `inet_pton` takes a `%zone` and writes its interface index into
    /// the address, so `fe80::1%en0` would read as another address.)
    static func ipv6(_ text: String) -> String? {
        guard text.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x3A) || ($0 >= 0x41 && $0 <= 0x46) || ($0 >= 0x61 && $0 <= 0x66) || $0 == 0x2E })
        else { return nil }
        var address = in6_addr()
        guard inet_pton(AF_INET6, text, &address) == 1 else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &address, &buffer, socklen_t(buffer.count)) != nil else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}
