import Credentials
import Foundation

/// One 1Password account the person listed (ofs-o8t): what 1Password knows it by, and the short name the person gave it.
public struct OnePasswordAccount: Equatable, Sendable {
    /// The account as 1Password shows it, or its ID: what the SDK is given to find it. Personal: never logged.
    public var account: String
    /// The person's short name for it ("personal", "work"); nil when they gave none.
    public var label: String?

    public init(account: String, label: String? = nil) {
        self.account = account
        self.label = label
    }

    /// What a candidate from this account carries (`CredentialCandidate.account`): the short name, else the account as
    /// typed.
    public var candidateLabel: String { label ?? account }
}

/// The 1Password provider's section of `credentials.json` (ofs-o8t): the accounts the person listed, in order.
///
/// ```json
/// {"version": 1, "providers": {"1password": {"accounts": [
///     {"account": "<name as 1Password shows it, or its ID>", "label": "<optional short name>"}]}}}
/// ```
///
/// - The single `"account"` key of earlier files is still read, as one account without a short name, when `"accounts"`
///   is absent. Settings writes `"accounts"` and drops `"account"`.
/// - The provider reads the section strictly (`accounts(in:)`): a malformed entry makes the file unusable, with the
///   entry's position in the reason and never a value. A repeated account is listed once, at its first place.
/// - Settings reads it leniently (`listing(of:)`), so an account a person typed by hand with a stray space shows up to be
///   corrected, and writes it (`fileData(replacing:over:)`) keeping every key it does not set: at the top, in other
///   providers' sections, in this section and in each account's entry. A file whose shape Settings cannot keep (not
///   JSON, another version, an entry that is not an object...) is never overwritten.
public enum OnePasswordAccounts {
    static let accountsKey = "accounts"
    static let accountKey = "account"
    static let labelKey = "label"

    /// The longest account accepted, as the bridge checks it.
    public static let maximumAccountLength = 256
    /// The longest short name accepted.
    public static let maximumLabelLength = 64

    // MARK: Checks

    /// Why `text` cannot be an account, in words that never quote it; nil when it can. A non-empty string of at most
    /// 256 characters, with no control character and no white space at either end.
    public static func accountProblem(_ text: String) -> String? {
        if text.isEmpty { return "is empty" }
        if text.count > maximumAccountLength { return "is longer than \(maximumAccountLength) characters" }
        if text.trimmingCharacters(in: .whitespacesAndNewlines) != text || hasControlCharacter(text) {
            return "has white space at an end or a control character"
        }
        return nil
    }

    /// Why `text` cannot be a short name, in words that never quote it; nil when it can (empty means none). At most 64
    /// characters, with no control character; white space at the ends is trimmed when it is read and written.
    public static func labelProblem(_ text: String) -> String? {
        if text.count > maximumLabelLength { return "is longer than \(maximumLabelLength) characters" }
        if hasControlCharacter(text) { return "has a control character" }
        return nil
    }

    private static func hasControlCharacter(_ text: String) -> Bool {
        text.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }

    /// A short name as stored: trimmed, and nil when nothing is left.
    static func normalizedLabel(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    // MARK: The provider's reading

    /// The accounts in the provider's section, in order, repeats dropped; empty when the section lists none. Failures
    /// name the key and the entry's position, never a value (an account is personal).
    static func accounts(in section: Data) -> Result<[OnePasswordAccount], OnePasswordProvider.ConfigFailure> {
        typealias Failure = OnePasswordProvider.ConfigFailure
        guard let object = (try? JSONSerialization.jsonObject(with: section)) as? [String: Any] else {
            return .failure(Failure("its \"1password\" provider is not an object"))
        }
        guard let listed = object[accountsKey] else {
            guard let value = object[accountKey] else { return .success([]) }
            guard let account = value as? String else { return .failure(Failure("its \"1password\" \"account\" is not a string")) }
            if let problem = accountProblem(account) { return .failure(Failure("its \"1password\" \"account\" \(problem)")) }
            return .success([OnePasswordAccount(account: account)])
        }
        guard let entries = listed as? [Any] else { return .failure(Failure("its \"1password\" \"accounts\" is not a list")) }
        var accounts: [OnePasswordAccount] = []
        for (index, value) in entries.enumerated() {
            let place = "its \"1password\" \"accounts\" entry \(index + 1)"
            guard let entry = value as? [String: Any] else { return .failure(Failure("\(place) is not an object")) }
            guard let accountValue = entry[accountKey] else { return .failure(Failure("\(place) has no \"account\"")) }
            guard let account = accountValue as? String else { return .failure(Failure("\(place) has an \"account\" that is not a string")) }
            if let problem = accountProblem(account) { return .failure(Failure("\(place) has an \"account\" that \(problem)")) }
            var label: String?
            switch entry[labelKey] {
            case nil, is NSNull: label = nil
            case let text as String:
                if let problem = labelProblem(text) { return .failure(Failure("\(place) has a \"label\" that \(problem)")) }
                label = normalizedLabel(text)
            default:
                return .failure(Failure("\(place) has a \"label\" that is not a string"))
            }
            guard !accounts.contains(where: { $0.account == account }) else { continue }
            accounts.append(OnePasswordAccount(account: account, label: label))
        }
        return .success(accounts)
    }

    // MARK: Settings

    /// One account as Settings lists it: the texts as the file has them, and where in the file's list the entry was, so
    /// a write keeps that entry's other keys.
    public struct Row: Equatable, Sendable {
        public var account: String
        /// The short name; empty for none.
        public var label: String
        /// The entry's index in the file's list when it was read; nil for an account Settings adds.
        public var fileIndex: Int?

        public init(account: String, label: String = "", fileIndex: Int? = nil) {
            self.account = account
            self.label = label
            self.fileIndex = fileIndex
        }
    }

    /// What Settings may show and change.
    public struct Listing: Equatable, Sendable {
        public var rows: [Row]
        /// Why Settings must leave the file alone (a write would lose what it cannot read); nil when it may change it.
        public var lockedReason: String?

        public init(rows: [Row], lockedReason: String? = nil) {
            self.rows = rows
            self.lockedReason = lockedReason
        }
    }

    /// The accounts in the file for Settings: every entry whose shape it can keep, even one whose account breaks the
    /// rules (so the person can correct it). A file it cannot keep gives no rows and the reason.
    public static func listing(of contents: CredentialsConfigFile.Contents) -> Listing {
        switch parse(contents) {
        case .failure(let unkeepable): return Listing(rows: [], lockedReason: unkeepable.reason)
        case .success(let parsed):
            let rows = parsed.entries.enumerated().map { index, entry in
                Row(account: entry[accountKey] as? String ?? "", label: entry[labelKey] as? String ?? "", fileIndex: index)
            }
            return Listing(rows: rows)
        }
    }

    /// Why Settings cannot write `rows`, or nil: every account keeps the rules, no account is listed twice, and every
    /// short name keeps its rules. Positions are 1-based; no value is quoted.
    public static func rowsProblem(_ rows: [Row]) -> String? {
        for (index, row) in rows.enumerated() {
            if let problem = accountProblem(row.account) { return "The account in row \(index + 1) \(problem)." }
            if let problem = labelProblem(row.label) { return "The short name in row \(index + 1) \(problem)." }
            if let earlier = rows[..<index].firstIndex(where: { $0.account == row.account }) {
                return "Rows \(earlier + 1) and \(index + 1) name the same account."
            }
        }
        return nil
    }

    /// Why a write changed nothing.
    public enum WriteError: Error, Equatable, CustomStringConvertible {
        /// The file's shape cannot be kept; the reason says what is wrong with it.
        case locked(String)
        /// The rows break a rule (`rowsProblem`).
        case invalid(String)

        public var description: String {
            switch self {
            case .locked(let reason), .invalid(let reason): reason
            }
        }
    }

    /// The file with its account list replaced by `rows`, keeping every other key: at the top, in other providers'
    /// sections, in the 1Password section (except the old single `"account"`, which the list replaces) and in each kept
    /// entry (matched by `Row.fileIndex`). Written pretty-printed with sorted keys; a short name that is empty is left
    /// out. Throws, and writes nothing, when the file cannot be kept or a row breaks a rule.
    public static func fileData(replacing rows: [Row], over contents: CredentialsConfigFile.Contents) throws(WriteError) -> Data {
        if let problem = rowsProblem(rows) { throw .invalid(problem) }
        let parsed: Parsed
        switch parse(contents) {
        case .failure(let unkeepable): throw .locked(unkeepable.reason)
        case .success(let read): parsed = read
        }
        var top = parsed.top
        top["version"] = 1
        var providers = top["providers"] as? [String: Any] ?? [:]
        var section = providers[OnePasswordProvider.providerName] as? [String: Any] ?? [:]
        section[accountKey] = nil
        section[accountsKey] = rows.map { row -> [String: Any] in
            var entry = row.fileIndex.flatMap { parsed.entries.indices.contains($0) ? parsed.entries[$0] : nil } ?? [:]
            entry[accountKey] = row.account
            entry[labelKey] = normalizedLabel(row.label)
            return entry
        }
        providers[OnePasswordProvider.providerName] = section
        top["providers"] = providers
        do {
            return try JSONSerialization.data(withJSONObject: top, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        } catch {
            throw .locked("Offstage could not encode credentials.json (\(error))")
        }
    }

    /// A file Settings can keep: its top level, and the 1Password section's entries (the old single account as one).
    private struct Parsed {
        var top: [String: Any]
        var entries: [[String: Any]]
    }

    /// Why Settings cannot keep the file, in words for the pane.
    private struct Unkeepable: Error {
        var reason: String
        init(_ reason: String) { self.reason = reason }
    }

    /// Reads the shape Settings keeps; the failure is the reason it cannot.
    private static func parse(_ contents: CredentialsConfigFile.Contents) -> Result<Parsed, Unkeepable> {
        let data: Data
        switch contents {
        case .missingFile: return .success(Parsed(top: [:], entries: []))
        case .unusable(let reason): return .failure(Unkeepable("credentials.json can't be used: \(reason)"))
        case .data(let bytes): data = bytes
        }
        if case .malformed(let reason) = CredentialsConfigFile.section(for: OnePasswordProvider.providerName, in: data) {
            return .failure(Unkeepable("credentials.json can't be used: \(reason)"))
        }
        guard let top = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return .failure(Unkeepable("credentials.json can't be used: it is not a JSON object"))
        }
        let section = (top["providers"] as? [String: Any])?[OnePasswordProvider.providerName] as? [String: Any] ?? [:]
        guard let listed = section[accountsKey] else {
            switch section[accountKey] {
            case nil: return .success(Parsed(top: top, entries: []))
            case let account as String: return .success(Parsed(top: top, entries: [[accountKey: account]]))
            default: return .failure(Unkeepable("credentials.json can't be used: its \"1password\" \"account\" is not a string"))
            }
        }
        guard let values = listed as? [Any] else { return .failure(Unkeepable("credentials.json can't be used: its \"1password\" \"accounts\" is not a list")) }
        var entries: [[String: Any]] = []
        for (index, value) in values.enumerated() {
            let place = "credentials.json can't be used: its \"1password\" \"accounts\" entry \(index + 1)"
            guard let entry = value as? [String: Any] else { return .failure(Unkeepable("\(place) is not an object")) }
            guard entry[accountKey] is String else { return .failure(Unkeepable("\(place) has no \"account\" text")) }
            switch entry[labelKey] {
            case nil, is NSNull, is String: break
            default: return .failure(Unkeepable("\(place) has a \"label\" that is not text"))
            }
            entries.append(entry)
        }
        return .success(Parsed(top: top, entries: entries))
    }
}
