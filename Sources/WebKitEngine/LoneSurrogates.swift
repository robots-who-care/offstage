import Foundation

/// Lone UTF-16 surrogates in page text (ofs-285.17). JavaScript strings are UTF-16 and may hold a surrogate with no
/// partner, and a page can put one in any text, name, value or title. Two things go wrong with one:
///
/// - JSON text escapes it (`\uD83D`: WebKit's text extraction writes it so, measured on `lone-surrogates.html`), and
///   Foundation's `JSONSerialization` rejects such an escape, so the whole document fails to parse. A page with one lone
///   surrogate in its text made the reader's parse of WebKit's extraction fail, so every snapshot of it came from the
///   DOM reader instead (`extractionUnreadable`), and the identity check's targeted extraction before a click failed.
/// - A string WebKit hands back from JavaScript is an `NSString` that keeps the unit. Swift's own views of it (characters,
///   scalars, UTF-8, UTF-16) correct it to U+FFFD, and the outgoing JSON encoder writes it so, but Foundation's
///   `NSString`-backed calls (`contains`, `range(of:)`, `replacingOccurrences`) still see the raw unit: a read's text
///   printed U+FFFD and yet did not contain it.
///
/// So page text is repaired where it enters: each lone surrogate becomes U+FFFD (the replacement character), as the
/// encoder writes it. Valid pairs (an emoji) and all other text are left exactly as they are.
enum LoneSurrogates {
    /// `text` as a native Swift string: one bridged from UTF-16 (`NSString`) is copied into UTF-8, each lone surrogate
    /// becoming U+FFFD on the way. A native string, which can hold no lone surrogate, is returned as it is, at no cost.
    static func repaired(_ text: String) -> String {
        guard !text.isContiguousUTF8 else { return text }
        var copy = text
        copy.makeContiguousUTF8()
        return copy
    }

    /// JSON text with each lone surrogate repaired, before Foundation parses it: raw ones (`repaired`), and each `\uXXXX`
    /// escape of a high surrogate that no low surrogate's escape follows, or of a low one that no high one's escape
    /// precedes, written `\uFFFD`. A valid escaped pair (`\uD83D\uDE00`) is kept. The scan follows JSON's escapes, so an
    /// escaped backslash before a `u` (`\\uD83D`, the six characters `\uD83D` as text) is left alone. Text with no
    /// escaped surrogate at all comes back as it is.
    static func repairedJSON(_ text: String) -> String {
        let text = repaired(text)
        guard mayHaveSurrogateEscape(text.utf8) else { return text }
        let bytes = Array(text.utf8)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            guard byte == backslash, index + 1 < bytes.count else {
                out.append(byte)
                index += 1
                continue
            }
            guard bytes[index + 1] == letterU, let unit = hexUnit(bytes, at: index + 2) else {
                // Any other escape, an escaped backslash included: both bytes as they are.
                out.append(byte)
                out.append(bytes[index + 1])
                index += 2
                continue
            }
            switch unit {
            case 0xD800...0xDBFF:
                if index + 12 <= bytes.count, bytes[index + 6] == backslash, bytes[index + 7] == letterU,
                   let low = hexUnit(bytes, at: index + 8), (0xDC00...0xDFFF).contains(low) {
                    out.append(contentsOf: bytes[index..<index + 12])
                    index += 12
                } else {
                    out.append(contentsOf: escapedReplacement)
                    index += 6
                }
            case 0xDC00...0xDFFF:
                out.append(contentsOf: escapedReplacement)
                index += 6
            default:
                out.append(contentsOf: bytes[index..<index + 6])
                index += 6
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    private static let backslash = UInt8(ascii: "\\")
    private static let letterU = UInt8(ascii: "u")
    private static let escapedReplacement = Array(#"\uFFFD"#.utf8)

    /// True when the bytes hold `\u` then `d` or `D` then a hex digit from 8 to f: the start of a surrogate's escape (or
    /// an escaped backslash before such text, which the full scan tells apart).
    private static func mayHaveSurrogateEscape(_ bytes: String.UTF8View) -> Bool {
        var state = 0
        for byte in bytes {
            switch (state, byte) {
            case (_, backslash): state = 1
            case (1, letterU): state = 2
            case (2, UInt8(ascii: "d")), (2, UInt8(ascii: "D")): state = 3
            case (3, UInt8(ascii: "8")...UInt8(ascii: "9")), (3, UInt8(ascii: "a")...UInt8(ascii: "f")),
                 (3, UInt8(ascii: "A")...UInt8(ascii: "F")): return true
            default: state = 0
            }
        }
        return false
    }

    /// The UTF-16 unit of the four hex digits at `start`, or nil when they are not four hex digits.
    private static func hexUnit(_ bytes: [UInt8], at start: Int) -> UInt16? {
        guard start + 4 <= bytes.count else { return nil }
        var value: UInt16 = 0
        for byte in bytes[start..<start + 4] {
            let digit: UInt8
            switch byte {
            case UInt8(ascii: "0")...UInt8(ascii: "9"): digit = byte - UInt8(ascii: "0")
            case UInt8(ascii: "a")...UInt8(ascii: "f"): digit = byte - UInt8(ascii: "a") + 10
            case UInt8(ascii: "A")...UInt8(ascii: "F"): digit = byte - UInt8(ascii: "A") + 10
            default: return nil
            }
            value = value << 4 | UInt16(digit)
        }
        return value
    }
}
