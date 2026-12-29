import Credentials
import Foundation
import Testing
@testable import FixtureCredentials

/// A clock stopped at one date: `currentDate()` is what one-time codes count from, `now()` never moves and `sleep`
/// returns at once.
struct FixedClock: CredentialClock {
    var date: Date

    func now() -> Duration { .seconds(1_000) }
    func sleep(until deadline: Duration) async throws {}
    func currentDate() -> Date { date }
}

/// The checkout's fixture file, read the way a test reads it: by path, and its values only for comparisons that
/// print nothing when they fail (a failing `#expect` prints its operands, and fixture values are never printed).
enum Checkout {
    /// `harness/fixtures/creds.json`, from this file's path (`<checkout>/Tests/FixtureCredentialsTests/...`).
    static let fixtureURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "harness/fixtures/creds.json")

    /// One item's string field from the file.
    static func value(_ key: String, ofItem id: String) throws -> String {
        let data = try Data(contentsOf: fixtureURL)
        let top = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let items = try #require(top["items"] as? [[String: Any]])
        let item = try #require(items.first { $0["id"] as? String == id })
        return try #require(item[key] as? String)
    }
}

/// 2026-01-01T00:00:00Z, a fixed date for codes.
let newYear2026 = Date(timeIntervalSince1970: 1_767_225_600)

func origin(_ text: String) -> CredentialOrigin {
    CredentialOrigin(url: URL(string: text)!)!
}

func provider(date: Date = newYear2026, fixtureURL: URL = Checkout.fixtureURL) -> FixtureCredentialProvider {
    FixtureCredentialProvider(fixtureURL: fixtureURL, clock: FixedClock(date: date))
}

/// Writes a fixture file to a fresh temporary folder and returns its URL.
func temporaryFixture(_ json: String) throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appending(path: "offstage-fixture-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let url = folder.appending(path: "creds.json")
    try Data(json.utf8).write(to: url)
    return url
}

/// A minimal valid file with the given items (JSON array text).
func fixtureJSON(items: String, marker: String = FixtureCredentialProvider.marker, version: String = "1") -> String {
    #"{"marker": "\#(marker)", "version": \#(version), "items": \#(items)}"#
}

@Suite("Fixture credential provider")
struct FixtureCredentialProviderTests {
    // MARK: The checkout's file

    @Test("the provider is named fixture, reads the checkout's creds.json by default, and that file carries the marker")
    func defaults() throws {
        #expect(FixtureCredentialProvider.providerName == "fixture")
        #expect(FixtureCredentialProvider().name == "fixture")
        #expect(FixtureCredentialProvider.defaultFixtureURL.standardizedFileURL == Checkout.fixtureURL.standardizedFileURL)
        #expect(FileManager.default.fileExists(atPath: FixtureCredentialProvider.defaultFixtureURL.path))
        let data = try Data(contentsOf: Checkout.fixtureURL)
        let top = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(top["marker"] as? String == FixtureCredentialProvider.marker)
        guard case .success(let file) = FixtureFile.decode(data) else {
            Issue.record("the checkout's creds.json does not decode")
            return
        }
        #expect(file.items.map(\.id) == ["login-a", "login-b", "totp", "port-18999", "never"])
        #expect(file.items.filter { $0.totp != nil }.map(\.id) == ["totp"])
    }

    @Test("state is ready with the checkout's file, without asking anything, and on a locked screen too")
    func stateReady() {
        #expect(provider().state() == .ready)
        #expect(provider().state().name == "ready")
    }

    @Test("state is unavailable with the reason for a missing, malformed or unmarked file, quoting no value")
    func stateUnavailable() throws {
        let missing = FileManager.default.temporaryDirectory.appending(path: "offstage-no-such-folder-\(UUID().uuidString)/creds.json")
        guard case .unavailable(let noFile) = provider(fixtureURL: missing).state() else {
            Issue.record("a missing file is not unavailable")
            return
        }
        #expect(noFile.contains("there is no fixture credentials file at"))

        let notJSON = try temporaryFixture("not json")
        guard case .unavailable(let malformed) = provider(fixtureURL: notJSON).state() else {
            Issue.record("a malformed file is not unavailable")
            return
        }
        #expect(malformed.contains("it is not a JSON object"))

        let unmarked = try temporaryFixture(fixtureJSON(items: #"[{"id": "a", "title": "A", "websites": [{"url": "http://127.0.0.1:*"}], "password": "unmarked-secret-value"}]"#,
                                                        marker: "some other file"))
        guard case .unavailable(let wrongMarker) = provider(fixtureURL: unmarked).state() else {
            Issue.record("a file without the marker is not unavailable")
            return
        }
        #expect(wrongMarker.contains("\"marker\" is not the fixture marker"))
        #expect(!wrongMarker.contains("unmarked-secret-value"))
    }

    // MARK: Candidates

    @Test("candidates per loopback origin, on any port: two items for 127.0.0.1, the code item for localhost")
    func candidatesPerOrigin() async throws {
        let fixture = provider()
        let ipv4 = try await fixture.candidates(for: origin("http://127.0.0.1:18461"))
        #expect(ipv4.map(\.id.rawValue) == ["fixture/login-a", "fixture/login-b"])
        #expect(ipv4.map(\.username) == ["fixture-user-a", "fixture-user-b"])
        #expect(ipv4.map(\.hasOneTimeCode) == [false, false])
        #expect(ipv4.first?.websites == [CredentialWebsite(url: "http://127.0.0.1:*", autofill: .anywhereOnWebsite)])
        #expect(ipv4.first?.title == "Fixture login A (127.0.0.1)")
        #expect(try await fixture.candidates(for: origin("http://127.0.0.1:52001")).count == 2, "any port")
        #expect(try await fixture.candidates(for: origin("http://127.0.0.1")).count == 2, "the default port")

        // The never item is never offered; the port-18999 item only on its port.
        let localhost = try await fixture.candidates(for: origin("http://localhost:18462"))
        #expect(localhost.map(\.id.rawValue) == ["fixture/totp"])
        #expect(localhost.first?.hasOneTimeCode == true)
        #expect(try await fixture.candidates(for: origin("http://localhost:18999")).map(\.id.rawValue) == ["fixture/totp", "fixture/port-18999"])
    }

    @Test("a site off this Mac gets no candidate over https, and is refused over http before the file is read")
    func candidatesOffLoopback() async throws {
        let fixture = provider()
        #expect(try await fixture.candidates(for: origin("https://example.test")).isEmpty)
        #expect(try await fixture.candidates(for: origin("https://login.example.test:8443")).isEmpty)
        await #expect(throws: CredentialError.self) { try await fixture.candidates(for: origin("http://example.test")) }
        do {
            _ = try await fixture.candidates(for: origin("http://example.test"))
        } catch {
            guard case .invalidRequest(let text) = error else {
                Issue.record("http off this Mac is not an invalid request: \(error)")
                return
            }
            #expect(text.contains("http://example.test cannot be filled from the fixture provider"))
        }
        // Refused before reading: the same answer with no file at all.
        let missing = FileManager.default.temporaryDirectory.appending(path: "offstage-no-such-folder-\(UUID().uuidString)/creds.json")
        do {
            _ = try await provider(fixtureURL: missing).candidates(for: origin("http://example.test"))
            Issue.record("http off this Mac was not refused")
        } catch {
            guard case .invalidRequest = error else {
                Issue.record("http off this Mac read the file first: \(error)")
                return
            }
        }
    }

    // MARK: Resolve

    @Test("resolve returns the item's password and username as secrets, bound to a matching frame")
    func resolve() async throws {
        let fixture = provider()
        let frame = origin("http://127.0.0.1:18461")
        let password = try await fixture.resolve(SecretRequest(item: CredentialItemID(rawValue: "fixture/login-a"), field: .password, origin: frame))
        let passwordMatches = try password.revealedString() == Checkout.value("password", ofItem: "login-a")
        #expect(passwordMatches, "the password is not creds.json's")
        #expect(password.description == SecretValue.redacted)
        let other = try await fixture.resolve(SecretRequest(item: CredentialItemID(rawValue: "fixture/login-b"), field: .password, origin: frame))
        let otherMatches = try other.revealedString() == Checkout.value("password", ofItem: "login-b")
        #expect(otherMatches, "the second item's password is not its own")
        let username = try await fixture.resolve(SecretRequest(item: CredentialItemID(rawValue: "fixture/login-a"), field: .username, origin: frame))
        #expect(username.revealedString() == "fixture-user-a")
    }

    @Test("resolve refuses an item for another origin, a never website, http off this Mac, and ids it did not issue")
    func resolveRefusals() async throws {
        let fixture = provider()
        let localhost = origin("http://localhost:18462")
        func failure(_ item: String, _ field: SecretField = .password, at frame: CredentialOrigin) async -> CredentialError? {
            do {
                _ = try await fixture.resolve(SecretRequest(item: CredentialItemID(rawValue: item), field: field, origin: frame))
                return nil
            } catch {
                return error
            }
        }
        #expect(await failure("fixture/login-a", at: localhost) == .originMismatch(origin: localhost, itemWebsites: ["http://127.0.0.1:*"]))
        #expect(await failure("fixture/never", at: localhost) == .originMismatch(origin: localhost, itemWebsites: ["http://localhost:*"]))
        #expect(await failure("fixture/port-18999", at: localhost) == .originMismatch(origin: localhost, itemWebsites: ["http://localhost:18999"]))
        if case .invalidRequest = await failure("fixture/login-a", at: origin("http://example.test")) {} else {
            Issue.record("http off this Mac was not refused")
        }
        if case .invalidRequest(let text) = await failure("vault1.item1", at: localhost) {
            #expect(text == "vault1.item1 is not an item id from the fixture provider's candidate list")
        } else {
            Issue.record("another provider's id was not refused")
        }
        #expect(await failure("fixture/no-such-item", at: localhost) == .notFound("the fixture file has no item no-such-item"))
    }

    @Test("an item without a username or a password says so")
    func missingFields() async throws {
        let url = try temporaryFixture(fixtureJSON(items: #"[{"id": "bare", "title": "Bare", "websites": [{"url": "http://localhost:*"}]}]"#))
        let fixture = provider(fixtureURL: url)
        let frame = origin("http://localhost:9000")
        for field in SecretField.allCases {
            do {
                _ = try await fixture.resolve(SecretRequest(item: CredentialItemID(rawValue: "fixture/bare"), field: field, origin: frame))
                Issue.record("a missing \(field) was resolved")
            } catch {
                #expect(error == .notFound("the item has no \(field.rawValue)"))
            }
        }
        let candidates = try await fixture.candidates(for: frame)
        #expect(candidates.map(\.username) == [nil])
        #expect(candidates.map(\.hasOneTimeCode) == [false])
    }

    // MARK: One-time codes

    @Test("the one-time code is RFC 6238's for the fixture secret at the clock's date, with its 30 s period")
    func oneTimeCode() async throws {
        let frame = origin("http://localhost:18462")
        let item = CredentialItemID(rawValue: "fixture/totp")
        // Expected values computed apart from this code (Python's hmac, base32 and RFC 6238's steps).
        let cases: [(seconds: TimeInterval, code: String)] = [(1_767_225_600, "979267"), (1_767_225_629, "979267"), (1_767_225_630, "073602")]
        for entry in cases {
            let code = try await provider(date: Date(timeIntervalSince1970: entry.seconds)).oneTimeCode(for: item, boundTo: frame)
            let matches = code.code.revealedString() == entry.code
            #expect(matches, "the code at \(entry.seconds) is not RFC 6238's")
            #expect(code.code.count == 6)
            #expect(code.period == .seconds(30))
            #expect(code.code.description == SecretValue.redacted)
        }
        let code = try await provider().oneTimeCode(for: item, boundTo: frame)
        #expect(code.remaining(at: newYear2026) == .seconds(30))
    }

    @Test("a code is refused for an item without one, for another origin, and off this Mac over http")
    func oneTimeCodeRefusals() async throws {
        let fixture = provider()
        do {
            _ = try await fixture.oneTimeCode(for: CredentialItemID(rawValue: "fixture/login-a"), boundTo: origin("http://127.0.0.1:18461"))
            Issue.record("an item without a code gave one")
        } catch {
            #expect(error == .notFound("the item has no one-time code"))
        }
        let ipv4 = origin("http://127.0.0.1:18461")
        do {
            _ = try await fixture.oneTimeCode(for: CredentialItemID(rawValue: "fixture/totp"), boundTo: ipv4)
            Issue.record("a code was given for another origin")
        } catch {
            #expect(error == .originMismatch(origin: ipv4, itemWebsites: ["http://localhost:*"]))
        }
        do {
            _ = try await fixture.oneTimeCode(for: CredentialItemID(rawValue: "fixture/totp"), boundTo: origin("http://example.test"))
            Issue.record("http off this Mac gave a code")
        } catch {
            guard case .invalidRequest = error else {
                Issue.record("http off this Mac is not an invalid request: \(error)")
                return
            }
        }
    }

    @Test("a cancelled caller gets cancelled")
    func cancellation() async {
        let fixture = provider()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await fixture.candidates(for: origin("http://127.0.0.1:18461"))
        }
        do {
            _ = try await task.value
            Issue.record("a cancelled call answered")
        } catch let error as CredentialError {
            #expect(error == .cancelled)
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }

    // MARK: The file's rules

    @Test("the file refuses a site off this Mac, a port with '*', repeated ids, bad secrets and wrong versions, quoting no value")
    func fileRules() {
        let website = #"[{"url": "http://localhost:*"}]"#
        let refusals: [(items: String, version: String, reason: String)] = [
            (#"[{"id": "a", "title": "A", "websites": [{"url": "https://real.example.com"}], "password": "kept-out-of-messages"}]"#, "1",
             "item 1: a website is not on this Mac (127.0.0.1, localhost or ::1): fixture items never name a real site"),
            (#"[{"id": "a", "title": "A", "websites": [{"url": "http://localhost:8080:*"}]}]"#, "1", "item 1: a website's \"url\" names a port and also '*'"),
            (#"[{"id": "a", "title": "A", "websites": [{"url": "ftp://localhost"}]}]"#, "1", "item 1: a website's \"url\" is not an http or https URL"),
            (#"[{"id": "a", "title": "A", "websites": [{"url": "http://localhost:*", "autofill": "sometimes"}]}]"#, "1",
             "item 1: a website's \"autofill\" is not anywhereOnWebsite, exactDomain or never"),
            (#"[{"id": "a", "title": "A", "websites": \#(website)}, {"id": "a", "title": "B", "websites": \#(website)}]"#, "1",
             "item 2 repeats an earlier item's id"),
            (#"[{"id": "a b", "title": "A", "websites": \#(website)}]"#, "1", "item 1: its \"id\" is not 1 to 64 letters, digits, '.', '_' or '-'"),
            (#"[{"id": "a", "title": "A", "websites": \#(website), "totp": {"secret": "not base32!"}}]"#, "1", "item 1: its \"totp\" \"secret\" is not base32"),
            (#"[{"id": "a", "title": "A", "websites": \#(website), "totp": {"secret": "GEZDGNBV", "digits": 4}}]"#, "1",
             "item 1: its \"totp\" \"digits\" is not 6 to 8 or its \"period\" is not a positive number of seconds"),
            (#"[{"id": "a", "title": "A", "websites": \#(website), "password": ""}]"#, "1", "item 1: its \"password\" is not a non-empty string"),
            (#"[{"id": "a", "title": "A", "websites": \#(website)}]"#, "2", "its \"version\" is not 1"),
            ("[]", "1", "its \"items\" is not a non-empty list"),
        ]
        for refusal in refusals {
            let data = Data(fixtureJSON(items: refusal.items, version: refusal.version).utf8)
            guard case .failure(let problem) = FixtureFile.decode(data) else {
                Issue.record("accepted: \(refusal.reason)")
                continue
            }
            #expect(problem.description == refusal.reason)
            #expect(!problem.description.contains("kept-out-of-messages"))
        }
    }

    @Test("the file accepts IPv6 loopback, explicit ports, https and every autofill rule, and applies the defaults")
    func fileAccepts() throws {
        let items = #"""
        [{"id": "v6", "title": "IPv6", "websites": [{"url": "http://[::1]:*"}, {"url": "https://localhost:8443", "autofill": "exactDomain"},
          {"url": "http://127.0.0.1:18461/login", "autofill": "never"}],
          "totp": {"secret": "gezd gnbv-gy3t qojq gezd gnbv gy3t qojq"}}]
        """#
        guard case .success(let file) = FixtureFile.decode(Data(fixtureJSON(items: items).utf8)) else {
            Issue.record("a valid file was refused")
            return
        }
        let item = try #require(file.items.first)
        #expect(item.websites.map(\.anyPort) == [true, false, false])
        #expect(item.websites.map(\.host) == ["::1", "localhost", "127.0.0.1"])
        #expect(item.websites.map(\.autofill) == [.anywhereOnWebsite, .exactDomain, .never])
        let totp = try #require(item.totp)
        #expect(totp.secret == Array("12345678901234567890".utf8))
        #expect(totp.algorithm == .sha1 && totp.digits == 6 && totp.period == 30)
        // The any-port website takes the frame's port; the matcher sees a concrete URL.
        #expect(item.websites[0].matchable(for: origin("http://[::1]:5000")).url == "http://[::1]:5000")
        #expect(item.websites[1].matchable(for: origin("http://[::1]:5000")).url == "https://localhost:8443")
    }
}

@Suite("TOTP (RFC 6238, RFC 4226)")
struct TOTPTests {
    static let sha1Seed = Array("12345678901234567890".utf8)
    static let sha256Seed = Array("12345678901234567890123456789012".utf8)
    static let sha512Seed = Array("1234567890123456789012345678901234567890123456789012345678901234".utf8)

    @Test("RFC 6238 appendix B: every test vector, for SHA-1, SHA-256 and SHA-512, 8 digits, 30 s steps")
    func rfc6238Vectors() throws {
        let vectors: [(seconds: TimeInterval, sha1: String, sha256: String, sha512: String)] = [
            (59, "94287082", "46119246", "90693936"),
            (1_111_111_109, "07081804", "68084774", "25091201"),
            (1_111_111_111, "14050471", "67062674", "99943326"),
            (1_234_567_890, "89005924", "91819424", "93441116"),
            (2_000_000_000, "69279037", "90698825", "38618901"),
            (20_000_000_000, "65353130", "77737706", "47863826"),
        ]
        let sha1 = try #require(TOTP(secret: Self.sha1Seed, algorithm: .sha1, digits: 8))
        let sha256 = try #require(TOTP(secret: Self.sha256Seed, algorithm: .sha256, digits: 8))
        let sha512 = try #require(TOTP(secret: Self.sha512Seed, algorithm: .sha512, digits: 8))
        for vector in vectors {
            let date = Date(timeIntervalSince1970: vector.seconds)
            #expect(String(decoding: sha1.code(at: date), as: UTF8.self) == vector.sha1, "SHA-1 at \(vector.seconds)")
            #expect(String(decoding: sha256.code(at: date), as: UTF8.self) == vector.sha256, "SHA-256 at \(vector.seconds)")
            #expect(String(decoding: sha512.code(at: date), as: UTF8.self) == vector.sha512, "SHA-512 at \(vector.seconds)")
        }
    }

    @Test("RFC 4226 appendix D: HOTP for counters 0 to 9, 6 digits")
    func rfc4226Vectors() throws {
        let expected = ["755224", "287082", "359152", "969429", "338314", "254676", "287922", "162583", "399871", "520489"]
        let generator = try #require(TOTP(secret: Self.sha1Seed))
        #expect((0..<10).map { String(decoding: generator.hotp(counter: UInt64($0)), as: UTF8.self) } == expected)
    }

    @Test("6 digits are the low digits of the 8-digit code, and a date before the epoch counts as the epoch")
    func digitsAndEpoch() throws {
        let six = try #require(TOTP(secret: Self.sha1Seed))
        #expect(String(decoding: six.code(at: Date(timeIntervalSince1970: 59)), as: UTF8.self) == "287082")
        #expect(six.code(at: Date(timeIntervalSince1970: -100)) == six.hotp(counter: 0))
        #expect(TOTP(secret: Self.sha1Seed, digits: 5) == nil)
        #expect(TOTP(secret: Self.sha1Seed, digits: 9) == nil)
        #expect(TOTP(secret: Self.sha1Seed, period: 0) == nil)
        #expect(TOTP(secret: []) == nil)
    }

    @Test("base32: RFC 4648's alphabet, case, spaces, hyphens and padding; anything else is refused")
    func base32() {
        #expect(TOTP.base32Decode("GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ") == Self.sha1Seed)
        #expect(TOTP.base32Decode("gezdgnbvgy3tqojq-gezd gnbv gy3t qojq") == Self.sha1Seed)
        #expect(TOTP.base32Decode("MZXW6===") == Array("foo".utf8))
        #expect(TOTP.base32Decode("MZXW6YQ=") == Array("foob".utf8))
        #expect(TOTP.base32Decode("MZXW6YTBOI======") == Array("foobar".utf8))
        #expect(TOTP.base32Decode("") == [])
        #expect(TOTP.base32Decode("GEZ1") == nil, "1 is not in the alphabet")
        #expect(TOTP.base32Decode("MZXW6=YQ") == nil, "text after padding")
        #expect(TOTP.base32Decode("MZXW7") == nil, "leftover bits that are not zero")
    }
}
