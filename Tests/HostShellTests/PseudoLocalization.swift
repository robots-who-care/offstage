import Foundation
import Testing

@testable import HostShell

/// A pseudo-localization of an English `.strings` table, made at test time so it cannot fall behind the English one: every
/// string is accented, about 40% longer by default (German and Finnish run that long) and bracketed, so clipped text shows at once
/// and a string that skipped the localizer stays plain. `%` placeholders and `\n` are left alone.
enum PseudoLocalization {
    private static let accents: [Character: Character] = [
        "a": "á", "e": "é", "i": "í", "o": "ó", "u": "ú", "c": "ç", "n": "ñ", "s": "š", "y": "ý", "z": "ž",
        "A": "Á", "E": "É", "I": "Í", "O": "Ó", "U": "Ú", "C": "Ç", "N": "Ñ", "S": "Š", "Y": "Ý", "Z": "Ž",
    ]
    private static let filler = ["ƒüŀŀ", "ẃòŕđś", "ĥéŕé", "ťòò", "ṕàđđíñğ", "ɓéŷòñđ", "ṫéxť"]

    /// The bracketed, accented, lengthened form of `english`.
    static func transform(_ english: String, growth: Double = 1.4) -> String {
        var accented = ""
        var inPlaceholder = false
        for character in english {
            if character == "%" { inPlaceholder = true }
            if inPlaceholder {
                accented.append(character)
                if character.isLetter && !"lh".contains(character) { inPlaceholder = false }
            } else {
                accented.append(accents[character] ?? character)
            }
        }
        // Whole words of filler keep the text breakable at spaces, as real translations are.
        var extra = ""
        var index = 0
        while (accented.count + extra.count + 4) < Int(Double(english.count) * growth) + 2 {
            extra += " " + filler[index % filler.count]
            index += 1
        }
        return "[" + accented + extra + "]"
    }

    /// Writes `pseudo.lproj/<table>.strings` under a new folder in the temporary directory, made from the English
    /// `<table>.strings` in `english`, and returns a localizer that reads it. The caller removes `root` when done.
    static func localizer(table: String, from english: Localizer, root: URL, growth: Double = 1.4) throws -> Localizer {
        let source = try #require(english.fixed(language: "en")?.bundle.url(forResource: table, withExtension: "strings"))
        let entries = try #require(NSDictionary(contentsOf: source) as? [String: String])
        let folder = root.appending(path: "pseudo.lproj", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var lines = ""
        for (key, value) in entries.sorted(by: { $0.key < $1.key }) {
            let escaped = transform(value, growth: growth).replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            lines += "\"\(key)\" = \"\(escaped)\";\n"
        }
        try lines.write(to: folder.appending(path: "\(table).strings"), atomically: true, encoding: .utf8)
        try pluralTable(table, from: english, into: folder, growth: growth)
        return Localizer(bundle: try #require(Bundle(path: folder.path)), locale: Locale(identifier: "en"))
    }

    /// Writes the pseudo form of the English `<table>.stringsdict`, when there is one: each plural form and the text of
    /// each format around its `%#@name@` variables.
    private static func pluralTable(_ table: String, from english: Localizer, into folder: URL, growth: Double) throws {
        guard let source = english.fixed(language: "en")?.bundle.url(forResource: table, withExtension: "stringsdict") else { return }
        let entries = try #require(NSDictionary(contentsOf: source) as? [String: [String: Any]])
        var pseudo: [String: [String: Any]] = [:]
        for (key, entry) in entries {
            var converted: [String: Any] = [:]
            for (name, value) in entry {
                if name == "NSStringLocalizedFormatKey", let format = value as? String {
                    converted[name] = transformFormat(format, growth: growth)
                } else if var rule = value as? [String: String] {
                    for (form, text) in rule where !form.hasPrefix("NSStringFormat") { rule[form] = transform(text, growth: growth) }
                    converted[name] = rule
                } else {
                    converted[name] = value
                }
            }
            pseudo[key] = converted
        }
        let data = try PropertyListSerialization.data(fromPropertyList: pseudo, format: .xml, options: 0)
        try data.write(to: folder.appending(path: "\(table).stringsdict"))
    }

    /// `transform` for a plural format: its `%#@name@` variables are kept as they are.
    static func transformFormat(_ format: String, growth: Double = 1.4) -> String {
        let variables = format.matches(of: /%(\d+\$)?#@[A-Za-z0-9_]+@/).map { String(format[$0.range]) }
        var masked = format
        for (index, variable) in variables.enumerated() {
            masked = masked.replacingOccurrences(of: variable, with: String(Character(Unicode.Scalar(0xE000 + index)!)))
        }
        var result = transform(masked, growth: growth)
        for (index, variable) in variables.enumerated() {
            result = result.replacingOccurrences(of: String(Character(Unicode.Scalar(0xE000 + index)!)), with: variable)
        }
        return result
    }
}
