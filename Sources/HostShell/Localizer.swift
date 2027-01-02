import Foundation

/// The one path every person-facing string takes (docs/architecture.md, "Localization"): menus, notifications, windows,
/// Settings, first run, About, tooltips and VoiceOver labels. A `Localizer` is a string-table bundle plus the locale
/// that formats what goes into those strings (dates, times, counts, sizes). Text an agent reads (tool replies, errors,
/// the untrusted labels, log lines) never goes through it: it stays English, and its exact wording is tested.
///
/// The tables are `.strings` and `.stringsdict` files in `<language>.lproj` folders of the module's resource bundle.
/// SwiftPM with the Command Line Tools alone cannot compile a String Catalog (`.xcstrings`: it needs `xcstringstool`,
/// which ships with Xcode), and it copies `.lproj` folders into the bundle as they are.
///
/// Keys are stable names ("firstRun.title"), not the English text, so rewording English never orphans a translation.
/// Every call passes a `comment` for the translator (what the words are, where they sit, any placeholder's meaning).
/// `scripts/check-l10n.zsh` checks that each key a call names exists in the English table.
public struct Localizer: Sendable {
    /// A bundle (or a `.lproj` folder used as one) that holds the tables.
    public let bundle: Bundle
    /// Formats numbers, dates and sizes placed into strings.
    public let locale: Locale

    /// What the app uses: the module's bundle, which picks the person's language, and their locale.
    public static let standard = Localizer(bundle: .module, locale: .autoupdatingCurrent)

    public init(bundle: Bundle, locale: Locale) {
        self.bundle = bundle
        self.locale = locale
    }

    /// The same tables read in one language, whatever the person's language is: `String(localized:locale:)` only
    /// formats with its locale and does not choose the language, so a fixed language needs that language's folder.
    /// Nil when the bundle has no such folder.
    public func fixed(language: String) -> Localizer? {
        guard let folder = bundle.path(forResource: language, ofType: "lproj"), let inLanguage = Bundle(path: folder) else { return nil }
        return Localizer(bundle: inLanguage, locale: Locale(identifier: language))
    }

    /// The string for `key` in `table`. A key the table lacks shows as the key, which is plain in a test and on screen.
    /// `comment` is for the translator and is not read at run time.
    public func string(_ key: String, table: String, comment: StaticString) -> String {
        bundle.localizedString(forKey: key, value: nil, table: table)
    }

    /// The string for `key` in `table` with `arguments` placed in its `%` placeholders, formatted with the locale.
    public func format(_ key: String, table: String, comment: StaticString, _ arguments: any CVarArg...) -> String {
        String(format: string(key, table: table, comment: comment), locale: locale, arguments: arguments)
    }

    /// A counted phrase: `key` is a plural rule in the table's `.stringsdict` (one, other, and the few, many and zero
    /// forms a language needs), with `count` as its `%lld`. The language's rules choose the form, not this code.
    public func plural(_ key: String, count: Int, table: String, comment: StaticString) -> String {
        String(format: string(key, table: table, comment: comment), locale: locale, count)
    }
}
