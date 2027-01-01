import Foundation
import MCP
import MCPTools
import OffstageEngine
import RelayWire
import Testing
@testable import MCPHost

/// A temporary folder tree for one test, removed when the test ends. Paths are the canonical spelling
/// (`/private/var/...`), as profile selection resolves them.
final class TemporaryTree {
    let root: String

    init() throws {
        let base = FileManager.default.temporaryDirectory.appending(path: "offstage-profiles-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        root = realpath(base.path, &buffer).map { String(cString: $0) } ?? base.path
    }

    deinit { try? FileManager.default.removeItem(atPath: root) }

    /// Creates `relative` (and its parents) as folders; returns its absolute path.
    @discardableResult
    func folder(_ relative: String) throws -> String {
        let path = root + "/" + relative
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    func link(_ relative: String, to target: String) throws -> String {
        let path = root + "/" + relative
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: target)
        return path
    }

    /// Writes `text` to `relative` and returns its URL.
    @discardableResult
    func file(_ relative: String, _ text: String) throws -> URL {
        let url = URL(fileURLWithPath: root + "/" + relative)
        try Data(text.utf8).write(to: url)
        return url
    }
}

private func request(flag: String? = nil, env: String? = nil, project: String? = nil, cwd: String = "/") -> ProfileRequest {
    ProfileRequest(flag: flag, environment: env, projectDirectory: project, currentDirectory: cwd)
}

private func folderName(_ path: String) -> String {
    CanonicalFolder.canonical(path)!.folderProfileName
}

// MARK: - Names

@Suite("Profile selection: profile names")
struct ProfileNameTests {
    @Test("1 to 64 ASCII letters, digits, '-', '_' and '.', starting with a letter or digit; lowercased")
    func rule() {
        for valid in ["work", "Work", "a", "9lives", "client-acme_2.0", String(repeating: "x", count: 64)] {
            #expect(ProfileName(valid) != nil, "\(valid)")
        }
        for invalid in ["", "-work", "_work", ".work", "work stuff", "wörk", "work/home", "work~1", "a:b",
                        String(repeating: "x", count: 65), " work", "work\n", "ｗork"] {
            #expect(ProfileName(invalid) == nil, "\(invalid.debugDescription)")
        }
        #expect(ProfileName("WoRk.Example")?.value == "work.example")
    }

    @Test("names compare without regard to case: Work and work are one profile")
    func caseFolding() {
        let selector = ProfileSelector()
        let upper = selector.resolve(request(flag: "Work"))
        let lower = selector.resolve(request(env: "work"))
        #expect(upper.profile?.name == "work" && lower.profile?.name == "work")
        #expect(upper.profile?.identity == lower.profile?.identity)
    }

    @Test("a value quoted in a message cannot reshape the line")
    func quoting() {
        #expect(ProfileName.quoted("a\nb\u{202E}c\"") == #""a\u{a}b\u{202e}c\"""#)
        #expect(ProfileName.quoted(String(repeating: "y", count: 100)).count == 83)
    }
}

// MARK: - Precedence

@Suite("Profile selection: precedence")
struct ProfilePrecedenceTests {
    @Test("1: --profile wins over OFFSTAGE_PROFILE, the map and the folder")
    func flagWins() throws {
        let tree = try TemporaryTree()
        let project = try tree.folder("proj")
        let map = try tree.file("profiles.json", #"{"version": 1, "folders": {"\#(project)": "mapped"}}"#)
        let resolution = ProfileSelector(mapFile: map).resolve(request(flag: "Flagged", env: "fromenv", project: project))
        #expect(resolution == .resolved(ResolvedProfile(name: "flagged", source: .flag, identity: .named("flagged"))))
    }

    @Test("2: OFFSTAGE_PROFILE when there is no flag, or the flag is empty")
    func environmentNext() throws {
        let tree = try TemporaryTree()
        let project = try tree.folder("proj")
        let map = try tree.file("profiles.json", #"{"version": 1, "folders": {"\#(project)": "mapped"}}"#)
        let selector = ProfileSelector(mapFile: map)
        for flag in [nil, ""] {
            let resolution = selector.resolve(request(flag: flag, env: "FromEnv", project: project))
            #expect(resolution.profile == ResolvedProfile(name: "fromenv", source: .env, identity: .named("fromenv")))
        }
    }

    @Test("3: the map's entry for the project folder when neither is set (empty counts as unset)")
    func mapNext() throws {
        let tree = try TemporaryTree()
        let project = try tree.folder("proj")
        let map = try tree.file("profiles.json", #"{"version": 1, "folders": {"\#(project)": "Mapped"}}"#)
        let resolution = ProfileSelector(mapFile: map).resolve(request(flag: "", env: "", project: project))
        #expect(resolution.profile == ResolvedProfile(name: "mapped", source: .map, identity: .named("mapped")))
        #expect(ProfileSelector(mapFile: map).resolve(request(flag: "mapped")).profile?.identity
                == resolution.profile?.identity, "a mapped name and the same name given by flag are one profile")
    }

    @Test("4: the project folder's own profile when nothing names one; CLAUDE_PROJECT_DIR, else the working folder")
    func folderLast() throws {
        let tree = try TemporaryTree()
        let project = try tree.folder("Proj")
        let elsewhere = try tree.folder("elsewhere")
        let selector = ProfileSelector(mapFile: URL(fileURLWithPath: tree.root + "/no-such-profiles.json"))
        let fromProject = try #require(selector.resolve(request(project: project, cwd: elsewhere)).profile)
        #expect(fromProject.source == .folder)
        #expect(fromProject.name == folderName(project) && fromProject.name.hasPrefix("proj~"))
        #expect(fromProject.identity == .folder(key: CanonicalFolder.canonical(project)!.key))
        let fromCwd = try #require(selector.resolve(request(project: "", cwd: elsewhere)).profile)
        #expect(fromCwd.name == folderName(elsewhere) && fromCwd.name.hasPrefix("elsewhere~"), "an empty CLAUDE_PROJECT_DIR counts as unset")
        #expect(selector.resolve(request(project: nil, cwd: elsewhere)).profile == fromCwd)
    }

    @Test("a store key gives back its identity, which names the profile as the selector did: the name, or the folder's derived name (ofs-0y0.19)")
    func identityFromStoreKey() throws {
        let tree = try TemporaryTree()
        let selector = ProfileSelector(mapFile: URL(fileURLWithPath: tree.root + "/no-such-profiles.json"))
        for folder in ["Proj", "Café Ünïcode", "with space"] {
            let path = try tree.folder(folder)
            let profile = try #require(selector.resolve(request(project: path)).profile)
            let identity = try #require(ProfileIdentity(storeKey: profile.identity.storeKey))
            #expect(identity == profile.identity)
            #expect(identity.shownName == profile.name, "\(folder)")
            #expect(!identity.shownName.contains("/"))
            // The menu's saved-logins item names the folder as the name has it, never the id suffix (ofs-1cv).
            let shownFolder = try #require(identity.folderName)
            #expect(profile.name == shownFolder + "~" + FolderProfileName.digest(of: CanonicalFolder.canonical(path)!.key), "\(folder)")
            #expect(!shownFolder.contains("~") && !shownFolder.contains("/"))
        }
        let named = try #require(selector.resolve(request(flag: "Work")).profile)
        #expect(ProfileIdentity(storeKey: named.identity.storeKey)?.shownName == named.name)
        #expect(ProfileIdentity(storeKey: named.identity.storeKey)?.folderName == nil, "a named profile has no folder")
        #expect(ProfileIdentity(storeKey: "work") == nil && ProfileIdentity(storeKey: "") == nil)
    }
}

// MARK: - Invalid values

@Suite("Profile selection: invalid values never fall through")
struct ProfileInvalidValueTests {
    @Test("an invalid --profile refuses the session, even with a valid OFFSTAGE_PROFILE, and says so")
    func invalidFlag() throws {
        let resolution = ProfileSelector().resolve(request(flag: "Work Stuff", env: "work"))
        let problem = try #require(resolution.problem)
        #expect(problem.source == .flag)
        #expect(problem.message.hasPrefix("Offstage could not choose a browser profile for this session, so it did nothing: the --profile value \"Work Stuff\""))
        #expect(problem.message.contains(ProfileName.rule))
        #expect(!problem.reason.contains("Work Stuff"), "the log reason holds no value")
    }

    @Test("an invalid OFFSTAGE_PROFILE refuses the session even when the map has an entry for the folder")
    func invalidEnvironment() throws {
        let tree = try TemporaryTree()
        let project = try tree.folder("proj")
        let map = try tree.file("profiles.json", #"{"version": 1, "folders": {"\#(project)": "mapped"}}"#)
        let problem = try #require(ProfileSelector(mapFile: map).resolve(request(env: "-bad", project: project)).problem)
        #expect(problem.source == .env)
        #expect(problem.message.contains("OFFSTAGE_PROFILE is \"-bad\", which is not a valid profile name"))
    }

    @Test("a map entry for this folder that names an invalid profile refuses it; other folders are unaffected")
    func invalidEntry() throws {
        let tree = try TemporaryTree()
        let project = try tree.folder("proj")
        let other = try tree.folder("other")
        let map = try tree.file("profiles.json", #"{"version": 1, "folders": {"\#(project)": "not valid!", "\#(other)": "fine"}}"#)
        let selector = ProfileSelector(mapFile: map)
        let problem = try #require(selector.resolve(request(project: project + "/sub")).problem)
        #expect(problem.source == .map)
        #expect(problem.message.contains("names \"not valid!\", which is not a valid profile name"))
        #expect(problem.message.contains("key \"…/proj\")") && !problem.message.contains(project),
                "the agent sees only the key's last component (the map file's own path is shown, as before)")
        #expect(selector.resolve(request(project: other)).profile?.name == "fine")
        #expect(selector.resolve(request(flag: "named", project: project)).profile?.name == "named", "a flag still wins")
        #expect(selector.mapStatus()?.state == "loaded" && selector.mapStatus()?.entries == 1)
        #expect(selector.mapStatus()?.problems.count == 1)
        #expect(selector.mapStatus()?.problems.first?.contains(project) == true, "status keeps the whole key for the person")
    }

    @Test("a key in a reply shows only its last component")
    func shortKeys() {
        #expect(ProfileMap.shortKey("/Volumes/Work/clients/acme/") == "…/acme")
        #expect(ProfileMap.shortKey("~/work") == "…/work")
        #expect(ProfileMap.shortKey("~") == "~" && ProfileMap.shortKey("~/") == "~")
        #expect(ProfileMap.shortKey("/") == "/" && ProfileMap.shortKey("/Volumes") == "/Volumes")
    }

    @Test("a malformed map file refuses sessions that would reach the map, and only those")
    func malformedFile() throws {
        let tree = try TemporaryTree()
        let project = try tree.folder("proj")
        for (text, reason) in [
            // Foundation's JSON reader takes a trailing comma (measured on macOS 27.3), so a cut-off file stands in.
            (#"{"version": 1, "folders": {"a": "b""#, "it is not valid JSON"),
            (#"[1, 2]"#, "its top level is not a JSON object"),
            (#"{"version": 2, "folders": {}}"#, "its \"version\" is not 1"),
            (#"{"version": true, "folders": {}}"#, "its \"version\" is not 1"),
            (#"{"version": 1}"#, "it has no \"folders\" object"),
        ] {
            let map = try tree.file("profiles.json", text)
            let selector = ProfileSelector(mapFile: map)
            let problem = try #require(selector.resolve(request(project: project)).problem, "\(text)")
            #expect(problem.source == .map)
            #expect(problem.message.contains("cannot be used: \(reason)"), "\(problem.message)")
            #expect(selector.resolve(request(flag: "work", project: project)).profile?.name == "work")
            #expect(selector.resolve(request(env: "work", project: project)).profile?.name == "work")
            #expect(selector.mapStatus()?.state == "malformed")
        }
    }

    @Test("the map's path in a message shows the home folder as ~")
    func homeShortened() throws {
        let tree = try TemporaryTree()
        let home = try tree.folder("home/me")
        let state = try tree.folder("home/me/Library/Application Support/Offstage")
        let map = try tree.file("home/me/Library/Application Support/Offstage/profiles.json", "{")
        _ = state
        let problem = try #require(ProfileSelector(mapFile: map, homeDirectory: home).resolve(request(project: home)).problem)
        #expect(problem.message.contains("(~/Library/Application Support/Offstage/profiles.json)"))
        #expect(!problem.message.contains(home))
    }
}

// MARK: - Folder identity

@Suite("Profile selection: folder canonicalization (on this Mac's volume)")
struct FolderCanonicalizationTests {
    @Test("a symlink, '..', a trailing slash and another case on a case-insensitive volume are one folder")
    func spellings() throws {
        let tree = try TemporaryTree()
        let project = try tree.folder("Real/Proj")
        try tree.folder("other")
        let link = try tree.link("link", to: tree.root + "/Real")
        let canonical = try #require(CanonicalFolder.canonical(project))
        #expect(canonical.path == project)
        for spelling in [link + "/Proj", project + "/", tree.root + "/other/../Real/Proj", link + "/../Real/./Proj//"] {
            #expect(CanonicalFolder.canonical(spelling) == canonical, "\(spelling)")
        }
        let sensitive = pathconf(tree.root, _PC_CASE_SENSITIVE) == 1
        let otherCase = CanonicalFolder.canonical(tree.root + "/REAL/proj")
        if sensitive {
            #expect(otherCase != canonical)
        } else {
            #expect(otherCase == canonical, "case-insensitive volume: the on-disk spelling comes back")
            #expect(otherCase?.path == project)
        }
        #expect(folderName(link + "/Proj/") == folderName(project))
    }

    @Test("on a case-sensitive volume the key keeps the case: two spellings are two folders with two profiles")
    func caseSensitiveVolume() throws {
        // This Mac's volume ignores case, so the probe stands in for a case-sensitive one (`pathconf` answering 1).
        let tree = try TemporaryTree()
        let project = try tree.folder("Real/Proj")
        let sensitive: (String) -> Bool = { _ in false }
        let exact = try #require(CanonicalFolder.canonical(project, volumeIgnoresCase: sensitive))
        #expect(exact.key == project.precomposedStringWithCanonicalMapping && exact.path == project)
        // A missing folder below `Real`: the lexical part keeps the case it was given.
        let upper = try #require(CanonicalFolder.canonical(tree.root + "/Real/Gone", volumeIgnoresCase: sensitive))
        let lower = try #require(CanonicalFolder.canonical(tree.root + "/Real/gone", volumeIgnoresCase: sensitive))
        #expect(upper.key != lower.key)
        #expect(upper.folderProfileName != lower.folderProfileName)
        #expect(upper.folderProfileName.hasPrefix("gone~") && lower.folderProfileName.hasPrefix("gone~"))
        // The probe asked about the deepest folder that exists, and the default probe folds on this volume.
        var asked: [String] = []
        _ = CanonicalFolder.canonical(tree.root + "/Real/Gone/deeper", volumeIgnoresCase: { asked.append($0); return true })
        #expect(asked == [tree.root + "/Real"])
        if CanonicalFolder.ignoresCase(at: tree.root) {
            #expect(CanonicalFolder.canonical(tree.root + "/Real/Gone")?.key == CanonicalFolder.canonical(tree.root + "/Real/gone")?.key)
        }
    }

    @Test("a composed and a decomposed spelling of one folder name give the same key bytes and the same profile")
    func unicodeSpellings() throws {
        // Swift's `==` treats canonically equivalent strings as equal, so the bytes are compared: the name's hash is
        // taken over them.
        let tree = try TemporaryTree()
        let composed = "Caf\u{e9}", decomposed = "Cafe\u{301}"
        try tree.folder(decomposed)
        let viaComposed = try #require(CanonicalFolder.canonical(tree.root + "/" + composed))
        let viaDecomposed = try #require(CanonicalFolder.canonical(tree.root + "/" + decomposed))
        #expect(Array(viaComposed.key.utf8) == Array(viaDecomposed.key.utf8))
        #expect(viaComposed.folderProfileName == viaDecomposed.folderProfileName && viaComposed.folderProfileName.hasPrefix("cafe~"))
        let missingComposed = try #require(CanonicalFolder.canonical(tree.root + "/Gone" + composed))
        let missingDecomposed = try #require(CanonicalFolder.canonical(tree.root + "/Gone" + decomposed))
        #expect(Array(missingComposed.key.utf8) == Array(missingDecomposed.key.utf8), "a missing folder too")
    }

    @Test("a folder that does not exist resolves from its standardized path, and keeps its identity once created")
    func missingFolder() throws {
        let tree = try TemporaryTree()
        try tree.folder("Real")
        let link = try tree.link("link", to: tree.root + "/Real")
        let missing = try #require(CanonicalFolder.canonical(link + "/Gone/./deeper/../"))
        #expect(missing.path == tree.root + "/Real/Gone")
        if pathconf(tree.root, _PC_CASE_SENSITIVE) != 1 {
            #expect(CanonicalFolder.canonical(tree.root + "/real/gone")?.key == missing.key, "a missing folder's key is case-folded")
        }
        let before = missing.folderProfileName
        try tree.folder("Real/Gone")
        #expect(CanonicalFolder.canonical(link + "/Gone")?.folderProfileName == before)
        #expect(CanonicalFolder.canonical(tree.root + "/Real/missing/../Gone") == CanonicalFolder.canonical(tree.root + "/Real/Gone"),
                "a '..' after a missing folder lands back in folders that exist")
    }

    @Test("relative paths are refused, or resolved against the working folder for CLAUDE_PROJECT_DIR")
    func relative() throws {
        let tree = try TemporaryTree()
        let project = try tree.folder("proj")
        #expect(CanonicalFolder.canonical("proj") == nil)
        #expect(CanonicalFolder.canonical("proj", relativeTo: tree.root) == CanonicalFolder.canonical(project))
        #expect(request(project: "proj", cwd: tree.root).folder == CanonicalFolder.canonical(project))
    }
}

@Suite("Profile selection: folder profile names")
struct FolderProfileNameTests {
    @Test("two folders with the same name get different profiles, each readable and never a name a person can give")
    func sameNameDifferentProfiles() throws {
        let tree = try TemporaryTree()
        let a = try tree.folder("a/site")
        let b = try tree.folder("b/site")
        let nameA = folderName(a), nameB = folderName(b)
        #expect(nameA != nameB)
        for name in [nameA, nameB] {
            #expect(name.hasPrefix("site~") && name.count == "site~".count + 12)
            #expect(ProfileName(name) == nil, "a folder profile's name can never be given by flag, env or map")
            #expect(!name.contains(tree.root) && !name.contains("/"))
        }
    }

    @Test("the readable part folds case, accents and width, keeps [a-z0-9._-], and falls back to 'folder'")
    func readable() {
        #expect(FolderProfileName.readable("Offstage") == "offstage")
        #expect(FolderProfileName.readable("Projets Été 2026") == "projets-ete-2026")
        #expect(FolderProfileName.readable(".config") == "config")
        #expect(FolderProfileName.readable("--a  b--") == "a-b")
        #expect(FolderProfileName.readable("项目") == "folder")
        #expect(FolderProfileName.readable("") == "folder")
        #expect(FolderProfileName.readable(String(repeating: "abc", count: 30)).count == 40)
        #expect(folderName("/").hasPrefix("folder~"))
    }

    @Test("the name is stable: the same key always gives the same 12 hex digits")
    func stable() {
        #expect(FolderProfileName.digest(of: "/users/me/proj") == FolderProfileName.digest(of: "/users/me/proj"))
        #expect(FolderProfileName.digest(of: "/users/me/proj") != FolderProfileName.digest(of: "/users/me/proj2"))
        #expect(FolderProfileName.digest(of: "/users/me/proj").allSatisfy { $0.isHexDigit } )
        // Checked against `printf %s /users/me/proj | shasum -a 256`.
        #expect(FolderProfileName.digest(of: "/users/me/proj") == "9ba6b041feff")
    }

    @Test("the longest name fits the 64-character limit names are held to")
    func longest() {
        let name = FolderProfileName.name(for: CanonicalFolder.canonical("/x/" + String(repeating: "a", count: 200))!)
        #expect(name.count == FolderProfileName.readableLength + 1 + FolderProfileName.digestLength && name.count <= ProfileName.maximumLength)
    }
}

// MARK: - The map

@Suite("Profile selection: the profile map")
struct ProfileMapTests {
    @Test("the longest entry covering the folder wins, by whole components")
    func longestPrefix() throws {
        let tree = try TemporaryTree()
        let clients = try tree.folder("clients")
        let acme = try tree.folder("clients/acme")
        let acmeSite = try tree.folder("clients/acme/site")
        let acmeExtra = try tree.folder("clients/acme-extra")
        let map = try tree.file("profiles.json", """
            {"version": 1, "folders": {"\(clients)": "clients", "\(acme)/": "acme", "\(acmeSite)": "acme-site"}}
            """)
        let selector = ProfileSelector(mapFile: map)
        #expect(selector.resolve(request(project: acme + "/deep/er")).profile?.name == "acme")
        #expect(selector.resolve(request(project: acmeSite)).profile?.name == "acme-site")
        #expect(selector.resolve(request(project: acmeExtra)).profile?.name == "clients", "acme does not cover acme-extra")
        #expect(selector.resolve(request(project: tree.root)).profile?.source == .folder)
    }

    @Test("'~' keys expand to the home folder; keys are canonicalized like folders (symlink, case)")
    func tildeKeys() throws {
        let tree = try TemporaryTree()
        let home = try tree.folder("home/me")
        let work = try tree.folder("home/me/Work")
        let link = try tree.link("worklink", to: work)
        let map = try tree.file("profiles.json", #"{"version": 1, "folders": {"~/work": "work", "~": "home"}}"#)
        let selector = ProfileSelector(mapFile: map, homeDirectory: home)
        let insensitive = pathconf(tree.root, _PC_CASE_SENSITIVE) != 1
        if insensitive {
            #expect(selector.resolve(request(project: work)).profile?.name == "work")
            #expect(selector.resolve(request(project: link + "/sub")).profile?.name == "work", "reached through a symlink")
        }
        #expect(selector.resolve(request(project: home + "/notes")).profile?.name == "home")
    }

    @Test("malformed entries are ignored or refuse their folder, each reported once")
    func malformedEntries() throws {
        let tree = try TemporaryTree()
        let parent = try tree.folder("parent")
        let child = try tree.folder("parent/child")
        let numbered = try tree.folder("numbered")
        let twice = try tree.folder("twice")
        let map = try tree.file("profiles.json", """
            {"version": 1, "extra": {"later": true}, "folders": {
              "\(parent)": "parent",
              "relative/child": "nope",
              "~someone/child": "nope",
              "\(numbered)": 7,
              "\(twice)": "one",
              "\(twice)/": "two",
              "\(twice)/.": "one"
            }}
            """)
        let selector = ProfileSelector(mapFile: map)
        #expect(selector.resolve(request(project: child)).profile?.name == "parent", "ignored keys cover nothing")
        #expect(selector.resolve(request(project: numbered)).problem?.message.contains("has a value that is not a string") == true)
        let conflict = try #require(selector.resolve(request(project: twice)).problem?.message)
        #expect(conflict.contains("is one of 3 entries naming this folder with different profiles"))
        #expect(!conflict.contains(twice), "the agent sees no full key")
        let status = try #require(selector.mapStatus())
        #expect(status.state == "loaded" && status.entries == 1)
        #expect(status.problems.count == 4, "\(status.problems)")
        #expect(status.problems.contains { $0.contains("name one folder with different profiles") })
        #expect(status.problems.contains { $0.contains("\"relative/child\": the key is not an absolute path") })
    }

    @Test("no file means no map; the file is read again when it changes")
    func rereadOnChange() throws {
        let tree = try TemporaryTree()
        let project = try tree.folder("proj")
        let url = URL(fileURLWithPath: tree.root + "/profiles.json")
        let selector = ProfileSelector(mapFile: url)
        #expect(selector.resolve(request(project: project)).profile?.source == .folder)
        #expect(selector.mapStatus() == ProfileMapStatus(state: "absent", entries: 0, problems: []))

        try tree.file("profiles.json", #"{"version": 1, "folders": {"\#(project)": "first"}}"#)
        #expect(selector.resolve(request(project: project)).profile?.name == "first")
        try tree.file("profiles.json", #"{"version": 1, "folders": {"\#(project)": "second"}}"#)
        #expect(selector.resolve(request(project: project)).profile?.name == "second")
        try FileManager.default.removeItem(at: url)
        #expect(selector.resolve(request(project: project)).profile?.source == .folder)
    }
}

// MARK: - Attach, status and reattach

@Suite("Profile selection: resolve at attach, status and reattach")
struct ProfileAttachTests {
    @Test("the profile is chosen at attach, before any call, anonymous helpers included, and a hook move carries it")
    func chosenAtAttach() async throws {
        let fixture = RegistryFixture()
        let ledger = fixture.registry.ledger
        ledger.attach(.fake(session: "s-flag", profile: "Work"))
        #expect(ledger.record(for: "s-flag")?.profile == "work")
        #expect(ledger.record(for: "s-flag")?.profileChoice?.resolution.source == .flag)
        #expect(ledger.record(for: "s-flag")?.engineSessionID == nil)

        let anonymous = ledger.attach(.fake(session: nil, helperPID: 6000, parentPID: 4600, profileEnvironment: "solo"))
        #expect(anonymous.kind == .anonymous && anonymous.profile.resolution.profile?.name == "solo")
        #expect(ledger.profileChoice(ofConnection: anonymous.connectionID)?.resolution.profile?.name == "solo")

        let answer = ledger.applySessionStart(SessionStartEvent(
            sessionID: "adopted", source: "startup", currentDirectory: "/work/project", transcriptPath: nil, ancestorPIDs: [4600]))
        #expect(answer.outcome == .rebound)
        #expect(ledger.record(for: "adopted")?.profile == "solo", "the session the anonymous helper adopts takes its profile")
    }

    @Test("status --json reports each session's profile and profile_source, and a refused one's problem")
    func status() async throws {
        let tree = try TemporaryTree()
        let project = try tree.folder("proj")
        let map = try tree.file("profiles.json", #"{"version": 1, "folders": {"\#(project)/mapped": "mapped"}}"#)
        let ledger = AttachmentLedger(profiles: ProfileSelector(mapFile: map))
        let registry = SessionRegistry(engine: RecordingEngine(), ledger: ledger)
        ledger.attach(.fake(session: "a", project: project, profile: "flagged"))
        ledger.attach(.fake(session: "b", project: project, profileEnvironment: "fromenv"))
        ledger.attach(.fake(session: "c", project: project + "/mapped"))
        ledger.attach(.fake(session: "d", project: project))
        ledger.attach(.fake(session: "e", project: project, profile: "no good"))

        let report = await StatusReporter(ledger: ledger, registry: registry, commands: nil).report(includeWindows: false)
        let byID = Dictionary(uniqueKeysWithValues: report.sessions.map { ($0.claudeSessionId, $0) })
        #expect(byID["a"]?.profile == "flagged" && byID["a"]?.profileSource == "flag")
        #expect(byID["b"]?.profile == "fromenv" && byID["b"]?.profileSource == "env")
        #expect(byID["c"]?.profile == "mapped" && byID["c"]?.profileSource == "map")
        #expect(byID["d"]?.profile == folderName(project) && byID["d"]?.profileSource == "folder")
        #expect(byID["e"]?.profile == nil && byID["e"]?.profileSource == "flag")
        #expect(byID["e"]?.profileProblem?.contains("the --profile value \"no good\"") == true)
        #expect(byID["a"]?.profileProblem == nil)
        #expect(report.profileMap == ProfileMapStatus(state: "loaded", entries: 1, problems: []))
        let json = report.jsonString()
        #expect(json.contains("\"profile_source\":\"folder\"") && json.contains("\"profile_map\""))

        let summaries = MCPHostService.summaries(of: ledger.snapshot().sessions, calls: [:])
        #expect(summaries.first { $0.claudeSessionID == "d" }?.profile == folderName(project), "the menu row shows the folder profile")
        #expect(summaries.first { $0.claudeSessionID == "e" }?.profile == HostSessionSummary.noProfile)
    }

    @Test("reattach with another profile and no browser yet: the record just changes, nothing is closed, no notice")
    func reattachWithoutBrowser() async throws {
        let fixture = RegistryFixture()
        let ledger = fixture.registry.ledger
        let first = ledger.attach(.fake(session: "s", profile: "alpha"))
        ledger.detach(connectionID: first.connectionID)
        let second = ledger.attach(.fake(session: "s", profile: "beta"))
        #expect(second.kind == .reattach && second.profileSwitch == nil)
        #expect(ledger.record(for: "s")?.profile == "beta")
        #expect(ledger.takeNotices(for: "s").isEmpty)
        let caller = CallerIdentity(claudeSessionID: "s", projectDirectory: nil, connectionID: second.connectionID)
        _ = try await fixture.registry.engineSession(for: caller)
        #expect(ledger.record(for: "s")?.profile == "beta")
    }

    @Test("reattach with another profile while a browser is open: it is closed, its tabs dropped, and the next reply says so once")
    func reattachWithBrowser() async throws {
        let fixture = RegistryFixture()
        let ledger = fixture.registry.ledger
        let first = ledger.attach(.fake(session: "s", profile: "alpha"))
        let firstCaller = CallerIdentity(claudeSessionID: "s", projectDirectory: nil, connectionID: first.connectionID)
        let oldSession = try await fixture.registry.engineSession(for: firstCaller)
        _ = try await fixture.registry.openTab(for: firstCaller)
        _ = try await fixture.registry.openTab(for: firstCaller)
        ledger.detach(connectionID: first.connectionID)

        let second = ledger.attach(.fake(session: "s", profileEnvironment: "beta"))
        let closed = try #require(second.profileSwitch)
        #expect(closed == AttachmentLedger.ProfileSwitch(claudeSessionID: "s", engineSession: oldSession, from: "alpha", to: "beta", tabCount: 2))
        let record = try #require(ledger.record(for: "s"))
        #expect(record.engineSessionID == nil && record.tabs.isEmpty && record.currentTab == nil && record.profile == "beta")
        await fixture.registry.retireBrowser(closed)
        #expect(await fixture.engine.unloaded == [oldSession])

        let caller = CallerIdentity(claudeSessionID: "s", projectDirectory: nil, connectionID: second.connectionID)
        let handler = ContractToolHandler(runner: NoteRunner(), contract: ResponseContract(redaction: RedactionSet()), gate: fixture.registry)
        let firstReply = try await text(of: handler.handle(ToolCall(tool: .tabs, arguments: [:], caller: caller)))
        #expect(firstReply.contains("profile: Offstage closed this session's browser on profile \"alpha\" because the session attached again with profile \"beta\" (from OFFSTAGE_PROFILE), and a browser never changes profile. Its 2 tabs are gone; the next call that needs a page opens a new browser on \"beta\"."))
        let secondReply = try await text(of: handler.handle(ToolCall(tool: .tabs, arguments: [:], caller: caller)))
        #expect(!secondReply.contains("profile:"), "said once")

        let newSession = try await fixture.registry.engineSession(for: caller)
        #expect(newSession != oldSession)
        #expect(await fixture.engine.createdOptions.count == 2)
    }

    @Test("reattach whose new profile is refused also closes the browser: the old profile's store is never served")
    func reattachRefused() async throws {
        let fixture = RegistryFixture()
        let ledger = fixture.registry.ledger
        let first = ledger.attach(.fake(session: "s", profile: "alpha"))
        _ = try await fixture.registry.engineSession(for: CallerIdentity(claudeSessionID: "s", projectDirectory: nil, connectionID: first.connectionID))
        let second = ledger.attach(.fake(session: "s", profile: "bad name"))
        #expect(second.profileSwitch?.to == nil && second.profileSwitch?.from == "alpha")
        let caller = CallerIdentity(claudeSessionID: "s", projectDirectory: nil, connectionID: second.connectionID)
        await #expect(throws: SessionRegistryError.self) { try await fixture.registry.engineSession(for: caller) }
        let handler = ContractToolHandler(runner: NoteRunner(), contract: ResponseContract(redaction: RedactionSet()), gate: fixture.registry)
        let result = try await handler.handle(ToolCall(tool: .navigate, arguments: [:], caller: caller))
        let reply = text(of: result)
        #expect(result.isError == true)
        #expect(reply.hasPrefix("Offstage could not choose a browser profile for this session, so it did nothing: the --profile value \"bad name\""))
        #expect(reply.contains("profile: Offstage closed this session's browser on profile \"alpha\" because the session attached again and no profile could be chosen for it. Its 0 tabs are gone."))
    }

    @Test("a browser being created when the profile changes is dropped, never recorded on the new profile")
    func creationRace() async throws {
        let fixture = RegistryFixture()
        await fixture.engine.setCreationDelay(.milliseconds(100))
        let ledger = fixture.registry.ledger
        let first = ledger.attach(.fake(session: "s", profile: "alpha"))
        let caller = CallerIdentity(claudeSessionID: "s", projectDirectory: nil, connectionID: first.connectionID)
        let creation = Task { try await fixture.registry.engineSession(for: caller) }
        try await Task.sleep(for: .milliseconds(20))
        ledger.attach(.fake(session: "s", profile: "beta"))
        await #expect(throws: SessionRegistryError.self) { try await creation.value }
        #expect(ledger.record(for: "s")?.engineSessionID == nil)
        #expect(await fixture.engine.unloaded.count == 1)
    }

    @Test("a refused session's calls fail before any tool runs; once the map is fixed the next call goes through")
    func gateAndRecheck() async throws {
        let tree = try TemporaryTree()
        let project = try tree.folder("proj")
        let map = try tree.file("profiles.json", #"{"version": 1, "folders": {"\#(project)": "bad name"}}"#)
        let ledger = AttachmentLedger(profiles: ProfileSelector(mapFile: map))
        let registry = SessionRegistry(engine: RecordingEngine(), ledger: ledger)
        let attachment = ledger.attach(.fake(session: "s", project: project))
        let caller = CallerIdentity(claudeSessionID: "s", projectDirectory: project, connectionID: attachment.connectionID)
        let runner = NoteRunner()
        let handler = ContractToolHandler(runner: runner, contract: ResponseContract(redaction: RedactionSet()), gate: registry)

        let refused = try await handler.handle(ToolCall(tool: .navigate, arguments: [:], caller: caller))
        #expect(refused.isError == true && text(of: refused).contains("the entry for this project folder in Offstage's profile map"))
        #expect(runner.calls.value == 0, "no tool ran")
        await #expect(throws: SessionRefusal.self) { try await registry.admit(caller) }

        try tree.file("profiles.json", #"{"version": 1, "folders": {"\#(project)": "good"}}"#)
        let admitted = try await handler.handle(ToolCall(tool: .navigate, arguments: [:], caller: caller))
        #expect(admitted.isError != true && runner.calls.value == 1)
        #expect(ledger.record(for: "s")?.profile == "good" && ledger.record(for: "s")?.profileChoice?.resolution.source == .map)
    }

    @Test("the evaluate switch follows the recorded profile")
    func policyFollowsProfile() async throws {
        /// Keyed by identity, as a real provider must be (`ProfilePolicyProviding`).
        struct OffFor: ProfilePolicyProviding {
            let identity: ProfileIdentity
            func policy(for profile: ResolvedProfile) -> ProfilePolicy {
                profile.identity == identity ? ProfilePolicy(allowsEvaluate: false, settingsPlace: "Settings, \(profile.name)") : .standard
            }
        }
        let tree = try TemporaryTree()
        let project = try tree.folder("proj")
        let folderProfile = folderName(project)
        let ledger = AttachmentLedger()
        let identity = ProfileIdentity.folder(key: try #require(CanonicalFolder.canonical(project)).key)
        let registry = SessionRegistry(engine: RecordingEngine(), ledger: ledger, policies: OffFor(identity: identity))
        let folder = ledger.attach(.fake(session: "folder", project: project))
        let named = ledger.attach(.fake(session: "named", project: project, profile: "work"))
        let folderCaller = CallerIdentity(claudeSessionID: "folder", projectDirectory: project, connectionID: folder.connectionID)
        let namedCaller = CallerIdentity(claudeSessionID: "named", projectDirectory: project, connectionID: named.connectionID)
        await #expect(throws: ProfilePolicyRefusal.evaluateOff(profile: folderProfile, settingsPlace: "Settings, \(folderProfile)")) {
            try await registry.requireEvaluateAllowed(for: folderCaller)
        }
        try await registry.requireEvaluateAllowed(for: namedCaller)
        #expect(try await registry.profilePolicy(for: namedCaller).profile == "work")
    }
}

// MARK: - Wire

@Suite("Profile selection: the hello and the preview command")
struct ProfileWireTests {
    @Test("a hello without the profile fields still decodes; the fields encode under their own keys")
    func helloCompatibility() throws {
        let old = #"{"CLAUDE_CODE_SESSION_ID":"s","CLAUDE_PROJECT_DIR":"/p","cwd":"/p","helper_pid":2,"ppid":1,"reconnect":false}"#
        let decoded = try JSONDecoder().decode(HelperHello.self, from: Data(old.utf8))
        #expect(decoded.profileFlag == nil && decoded.profileEnvironment == nil && decoded.claudeSessionID == "s")
        let encoded = WireMessage.encode(HelperHello.fake(session: "s", profile: "work", profileEnvironment: "env"))
        #expect(encoded.contains(#""profile_flag":"work""#) && encoded.contains(#""OFFSTAGE_PROFILE":"env""#))
        #expect(!WireMessage.encode(HelperHello.fake(session: "s")).contains("profile"), "absent fields are left out")
        let environment = HelperHello.forCurrentProcess(environment: ["OFFSTAGE_PROFILE": "x"], profileFlag: "y")
        #expect(environment.profileEnvironment == "x" && environment.profileFlag == "y")
    }

    @Test("profile-preview answers what a hello would get, without attaching it")
    func preview() async throws {
        let fixture = HostFixture()
        let helper = fixture.connectHelper()
        let hello = HelperHello.fake(session: "preview-only", project: "/work/project", profile: "Previewed")
        let json = try #require(await helper.ask(ProfilePreview.commandPrefix + WireMessage.encode(hello)))
        let preview = try JSONDecoder().decode(ProfilePreview.self, from: Data(json.utf8))
        #expect(preview.profile == "previewed" && preview.source == "flag" && preview.problem == nil && preview.folder == "project")
        #expect(fixture.ledger.record(for: "preview-only") == nil, "nothing attached")

        let refused = try #require(await helper.ask(ProfilePreview.commandPrefix + WireMessage.encode(HelperHello.fake(session: nil, profileEnvironment: "?"))))
        let refusal = try JSONDecoder().decode(ProfilePreview.self, from: Data(refused.utf8))
        #expect(refusal.profile == nil && refusal.source == "env" && refusal.problem?.contains("OFFSTAGE_PROFILE") == true)
        helper.disconnect()
    }
}

// MARK: - Helpers

/// Answers every call with a note and counts the calls.
private struct NoteRunner: ToolRunning {
    let calls = Counter()

    func run(_ call: ToolCall) async throws -> ToolReply {
        calls.increment()
        return .note("ran \(call.tool.rawValue)")
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
    func increment() { lock.lock(); count += 1; lock.unlock() }
}

private func text(of result: CallTool.Result) -> String {
    result.content.compactMap { if case .text(let text, _, _) = $0 { text } else { nil } }.joined(separator: "\n")
}
