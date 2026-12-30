import Credentials
import Foundation

/// `harness/fixtures/creds.json`, read and checked: the fixture provider's items (ofs-57v.3). The file is test data
/// and says so in its `marker`; harness/fixtures/README.md describes the format.
///
/// ```json
/// {"marker": "<FixtureCredentialProvider.marker>", "version": 1, "items": [
///   {"id": "login-a", "title": "...", "websites": [{"url": "http://127.0.0.1:*", "autofill": "anywhereOnWebsite"}],
///    "username": "...", "password": "...", "totp": {"secret": "<base32>", "algorithm": "SHA1", "digits": 6, "period": 30}}]}
/// ```
///
/// - Every website must be on this Mac: http or https on 127.0.0.1, localhost or ::1. A port of `*` matches any port,
///   because the fixture servers' ports vary (harness/fixtures/serve.zsh takes `FIXTURE_PORT1` and `FIXTURE_PORT2`).
/// - `autofill` is `anywhereOnWebsite` (the default), `exactDomain` or `never`, as the real provider reads 1Password's
///   rules. `username`, `password` and `totp` are optional; `totp`'s `algorithm` defaults to SHA1, `digits` to 6 (6 to
///   8) and `period` to 30 seconds.
/// - Ids are 1 to 64 letters, digits, `.`, `_` or `-`, unique in the file. Other keys are ignored.
/// - Problems never quote a value from the file.
struct FixtureFile: Sendable {
    /// The largest file read, as for `credentials.json`.
    static let maximumBytes = 64 * 1024
    /// The hosts a website may name: the fixture servers' (harness/fixtures/serve.zsh) and IPv6 loopback. Narrower than
    /// `CredentialOrigin.isLoopback`, which takes all of 127.0.0.0/8 and any spelling of an address.
    static let loopbackHosts: Set<String> = ["127.0.0.1", "localhost", "::1"]

    /// One item: a login with its websites, and optionally a one-time code.
    struct Item: Sendable {
        var id: String
        var title: String
        var websites: [Website]
        var username: String?
        var password: SecretValue?
        var totp: TOTP?
    }

    /// A website an item is for, on this Mac.
    struct Website: Sendable {
        /// The URL as the file stores it, a `*` port included.
        var stored: String
        var scheme: String
        var host: String
        /// The port the website names (nil: the scheme's default); ignored when `anyPort` is true.
        var port: Int?
        /// True for a stored port of `*`: the website matches its host on every port.
        var anyPort: Bool
        var autofill: CredentialWebsite.Autofill

        /// The website as the origin matcher sees it for a frame at `origin`: an any-port website takes the frame's
        /// port, so the shared matcher's host, port and autofill rules decide the rest exactly as they do for the real
        /// provider.
        func matchable(for origin: CredentialOrigin) -> CredentialWebsite {
            let port = anyPort ? origin.effectivePort : port
            let url = CredentialOrigin(scheme: scheme, host: host, port: port)?.description ?? stored
            return CredentialWebsite(url: url, autofill: autofill)
        }

        /// The website as a candidate list shows it: the stored URL.
        var shown: CredentialWebsite { CredentialWebsite(url: stored, autofill: autofill) }
    }

    var items: [Item]

    // MARK: Reading

    /// Why a fixture file cannot be used. The text names the path and the problem, never a value.
    struct Problem: Error, Equatable, CustomStringConvertible {
        var description: String
    }

    /// Reads and checks the file. The path appears in problems as `~/...` under the home folder.
    static func load(from url: URL) -> Result<FixtureFile, Problem> {
        let place = displayPath(url)
        let data: Data
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            if let size = attributes[.size] as? Int, size > maximumBytes {
                return .failure(Problem(description: "the fixture credentials file \(place) is larger than \(maximumBytes) bytes"))
            }
            data = try Data(contentsOf: url)
        } catch {
            if !FileManager.default.fileExists(atPath: url.path) {
                return .failure(Problem(description: "there is no fixture credentials file at \(place) (harness/fixtures/creds.json of the checkout this dev build was built from)"))
            }
            return .failure(Problem(description: "the fixture credentials file \(place) cannot be read (\((error as NSError).localizedDescription))"))
        }
        return decode(data).mapError { reason in
            Problem(description: "the fixture credentials file \(place) cannot be used: \(reason.description)")
        }
    }

    /// Checks a file's bytes. The problem is the reason alone, without the path.
    static func decode(_ data: Data) -> Result<FixtureFile, Problem> {
        guard data.count <= maximumBytes else { return .failure(Problem(description: "it is larger than \(maximumBytes) bytes")) }
        guard let top = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return .failure(Problem(description: "it is not a JSON object"))
        }
        guard top["marker"] as? String == FixtureCredentialProvider.marker else {
            return .failure(Problem(description: "its \"marker\" is not the fixture marker, so it is not Offstage's test data"))
        }
        guard let version = top["version"] as? NSNumber, CFGetTypeID(version) == CFNumberGetTypeID(), version == 1 else {
            return .failure(Problem(description: "its \"version\" is not 1"))
        }
        guard let entries = top["items"] as? [Any], !entries.isEmpty else {
            return .failure(Problem(description: "its \"items\" is not a non-empty list"))
        }
        var items: [Item] = []
        for (index, entry) in entries.enumerated() {
            switch item(entry) {
            case .success(let item):
                guard !items.contains(where: { $0.id == item.id }) else {
                    return .failure(Problem(description: "item \(index + 1) repeats an earlier item's id"))
                }
                items.append(item)
            case .failure(let reason):
                return .failure(Problem(description: "item \(index + 1): \(reason.description)"))
            }
        }
        return .success(FixtureFile(items: items))
    }

    private static func item(_ entry: Any) -> Result<Item, Problem> {
        guard let object = entry as? [String: Any] else { return .failure(Problem(description: "it is not an object")) }
        guard let id = object["id"] as? String, isValidID(id) else {
            return .failure(Problem(description: "its \"id\" is not 1 to 64 letters, digits, '.', '_' or '-'"))
        }
        guard let title = object["title"] as? String, !title.isEmpty else {
            return .failure(Problem(description: "its \"title\" is not a non-empty string"))
        }
        guard let websiteEntries = object["websites"] as? [Any], !websiteEntries.isEmpty else {
            return .failure(Problem(description: "its \"websites\" is not a non-empty list"))
        }
        var websites: [Website] = []
        for entry in websiteEntries {
            switch website(entry) {
            case .success(let website): websites.append(website)
            case .failure(let reason): return .failure(reason)
            }
        }
        var item = Item(id: id, title: title, websites: websites)
        for key in ["username", "password"] where object[key] != nil {
            guard let value = object[key] as? String, !value.isEmpty else {
                return .failure(Problem(description: "its \"\(key)\" is not a non-empty string"))
            }
            if key == "username" { item.username = value } else { item.password = SecretValue(value) }
        }
        if let entry = object["totp"] {
            switch totp(entry) {
            case .success(let totp): item.totp = totp
            case .failure(let reason): return .failure(reason)
            }
        }
        return .success(item)
    }

    private static func website(_ entry: Any) -> Result<Website, Problem> {
        guard let object = entry as? [String: Any], let stored = object["url"] as? String else {
            return .failure(Problem(description: "a website is not an object with a \"url\" string"))
        }
        let anyPort = stored.hasSuffix(":*")
        guard stored.contains("://"), let url = URL(string: anyPort ? String(stored.dropLast(2)) : stored),
              let origin = CredentialOrigin(url: url), origin.scheme == "http" || origin.scheme == "https" else {
            return .failure(Problem(description: "a website's \"url\" is not an http or https URL"))
        }
        guard loopbackHosts.contains(origin.host) else {
            return .failure(Problem(description: "a website is not on this Mac (127.0.0.1, localhost or ::1): fixture items never name a real site"))
        }
        guard !anyPort || url.port == nil else {
            return .failure(Problem(description: "a website's \"url\" names a port and also '*'"))
        }
        let autofill: CredentialWebsite.Autofill
        switch object["autofill"] {
        case nil: autofill = .anywhereOnWebsite
        case let name as String:
            guard let known = CredentialWebsite.Autofill(rawValue: name) else {
                return .failure(Problem(description: "a website's \"autofill\" is not anywhereOnWebsite, exactDomain or never"))
            }
            autofill = known
        default:
            return .failure(Problem(description: "a website's \"autofill\" is not a string"))
        }
        return .success(Website(stored: stored, scheme: origin.scheme, host: origin.host, port: origin.port, anyPort: anyPort,
                                autofill: autofill))
    }

    private static func totp(_ entry: Any) -> Result<TOTP, Problem> {
        guard let object = entry as? [String: Any] else { return .failure(Problem(description: "its \"totp\" is not an object")) }
        guard let text = object["secret"] as? String, let secret = TOTP.base32Decode(text), !secret.isEmpty else {
            return .failure(Problem(description: "its \"totp\" \"secret\" is not base32"))
        }
        var algorithm = TOTP.Algorithm.sha1
        if let value = object["algorithm"] {
            guard let name = value as? String, let known = TOTP.Algorithm(rawValue: name.uppercased()) else {
                return .failure(Problem(description: "its \"totp\" \"algorithm\" is not SHA1, SHA256 or SHA512"))
            }
            algorithm = known
        }
        guard let digits = integer(object["digits"], default: 6), let period = integer(object["period"], default: 30),
              let totp = TOTP(secret: secret, algorithm: algorithm, digits: digits, period: period) else {
            return .failure(Problem(description: "its \"totp\" \"digits\" is not 6 to 8 or its \"period\" is not a positive number of seconds"))
        }
        return .success(totp)
    }

    /// A whole JSON number, or `fallback` when absent; nil for anything else.
    private static func integer(_ value: Any?, default fallback: Int) -> Int? {
        guard let value else { return fallback }
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFNumberGetTypeID(),
              number.doubleValue == number.doubleValue.rounded(), abs(number.doubleValue) < 1e9 else { return nil }
        return number.intValue
    }

    static func isValidID(_ id: String) -> Bool {
        (1...64).contains(id.count)
            && id.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0)) }
    }

    /// A path as problems show it: `~/...` under the home folder.
    static func displayPath(_ url: URL) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let path = url.path
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }
}
