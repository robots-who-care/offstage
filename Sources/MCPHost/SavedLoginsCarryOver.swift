import CryptoKit
import Darwin
import Foundation
import Synchronization

/// An offer to the person, in Offstage's own UI (one notification, then Settings' Profiles pane), to carry the saved logins
/// of a folder that looks moved over to a new
/// folder's profile (ofs-bkw). A moved or renamed folder is a new profile identity, so its saved logins would not follow it.
public struct SavedLoginsOffer: Sendable, Equatable {
    /// A profile whose folder is gone and whose logins the new folder's profile could take over.
    public struct Candidate: Sendable, Equatable {
        /// The old folder's identity (`folder:<key>`). It holds the whole path, so it never reaches a log, a reply or
        /// `status --json`.
        let storeKey: String
        /// The old folder's profile name (`site~3f9a2c1d5e6b`): the candidate's name in `status --json` and the dev hook,
        /// with no path in it.
        public let profile: String
        /// The old folder's last component, as its key spells it (lowercase where the volume ignores case).
        public let folderName: String
        /// Where the folder was, for the person's eyes only: the key with the home folder shown as `~`.
        public let location: String
        /// The store the old identity mapped to when the offer was made; an answer checks it still does.
        let store: UUID

        public init(storeKey: String, profile: String, folderName: String, location: String, store: UUID) {
            self.storeKey = storeKey
            self.profile = profile
            self.folderName = folderName
            self.location = location
            self.store = store
        }
    }

    /// The new folder's identity (`folder:<key>`), never shown.
    public let storeKey: String
    /// The new folder's profile name, for the log.
    public let profile: String
    /// Every candidate, in the order of their locations.
    public internal(set) var candidates: [Candidate]
    /// Where the new folder is, the home folder shown as `~`, for the person's eyes only (ofs-l9d); nil when unknown.
    public let location: String?

    public init(storeKey: String, profile: String, candidates: [Candidate], location: String? = nil) {
        self.storeKey = storeKey
        self.profile = profile
        self.candidates = candidates
        self.location = location
    }
}

/// Whether a persistent store holds anything worth carrying over (ofs-bkw). The app's reads the store's folder.
public protocol SavedStoreContents: Sendable {
    func holdsData(_ store: UUID) -> Bool
}

/// A store's contents read from its folder under WebKit's data root (`<root>/<identifier in lowercase>`, as WebKit names
/// it): it holds data when the folder is a real folder (not a link) with at least one regular file that is not empty.
/// The walk follows no link and stops at the first such file, or after `maximumEntries` entries (a store that large
/// counts as holding data). With no root (a process that is not Offstage's bundle, tests) no store holds anything.
///
/// Loose on purpose: a store a browser opened once may count as holding data though it has no login, and then the person
/// is offered a store with nothing in it, which is harmless; a store with logins must never be missed.
public struct StoreFolderContents: SavedStoreContents {
    /// How many entries the walk looks at before it counts the store as holding data.
    public static let maximumEntries = 20_000

    public let dataRoot: URL?

    public init(dataRoot: URL?) {
        self.dataRoot = dataRoot
    }

    public func holdsData(_ store: UUID) -> Bool {
        guard let dataRoot else { return false }
        let folder = dataRoot.appending(path: store.uuidString.lowercased(), directoryHint: .isDirectory)
        var status = stat()
        guard lstat(folder.path, &status) == 0, status.st_mode & S_IFMT == S_IFDIR else { return false }
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey]
        guard let walk = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys, options: [],
                                                        errorHandler: { _, _ in true }) else { return false }
        var seen = 0
        for case let entry as URL in walk {
            seen += 1
            if seen > Self.maximumEntries { return true }
            guard let values = try? entry.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            if (values.fileSize ?? 0) > 0 { return true }
        }
        return false
    }
}

/// Finds and keeps the offers to carry a moved folder's saved logins over (ofs-bkw), and the pairs the person declined.
///
/// **When.** The ledger asks at every attach (`detect`). A session on its project folder's own profile (the folder step,
/// never a named profile), that is not a test session, whose identity has no pending offer and no store with data of its
/// own, gets an offer when `profile-stores.json` has at least one *candidate*:
/// - another folder identity whose last component is the same (compared with case and Unicode form folded);
/// - whose path no longer exists (nothing at all there, not even a file), on a volume that is there: a path under
///   `/Volumes/<name>` whose volume is not mounted is not a moved folder. Only `lstat`'s ENOENT or ENOTDIR counts as
///   gone; a path it cannot examine (a parent that cannot be searched, a protected location, an I/O error) may still be
///   there, so it is never offered;
/// - whose store holds data (`SavedStoreContents`);
/// - and whose pair with this identity the person has not declined.
///
/// Every candidate is listed; nothing is ever carried over without the person's choice. The offer lasts while the app runs
/// and until it is answered, even after the new profile's first browser makes an empty store of its own; after a relaunch it
/// is found again while that store is still empty.
///
/// **Answers.** Carry Over is the registry's (`SessionRegistry.answerSavedLoginsOffer`): it checks the candidate again and
/// points the new identity at the old store in one write of the map, removing the old identity's entry. Not Now keeps the new
/// profile as it is and remembers the pair, so it is never offered again: `carry-over-declines.json` in the state folder holds
/// one SHA-256 digest per declined pair, never a path. A declines file that cannot be used is never written over; the pair is
/// then remembered until the app quits, and the log says why.
///
/// Keys hold full paths and identifiers stand for a person's stores, so the log names profiles by their shown names only.
public final class SavedLoginsCarryOver: Sendable {
    /// The declines file's name in the state folder.
    public static let declinesFileName = "carry-over-declines.json"
    /// Larger declines files are not read.
    static let maximumDeclinesBytes = 1 << 20

    let stores: ProfileStoreMap
    private let contents: any SavedStoreContents
    private let declinesFile: URL?
    private let writeDeclines: @Sendable (Data) throws -> Void
    private let pathPresence: @Sendable (String) -> PathPresence
    private let home: String?
    let log: @Sendable (String) -> Void

    private struct State {
        /// Pending offers by the new identity's store key.
        var offers: [String: SavedLoginsOffer] = [:]
        /// The sessions told that an offer waits for their profile, by the new identity's store key.
        var told: [String: Set<String>] = [:]
        /// Declines the file could not keep, for the rest of the app's life.
        var declinedHere: Set<String> = []
    }

    private let state = Mutex(State())

    /// - Parameters:
    ///   - stores: the profiles' store map (`profile-stores.json`).
    ///   - contents: tells a store with data from an empty or missing one.
    ///   - declinesFile: `carry-over-declines.json` in the state folder; nil keeps declines in memory only.
    ///   - writeDeclines: writes the whole declines file (the app's is `StateDirectory.write`, 0600 and atomic).
    ///   - pathPresence: whether anything is at a path, nothing is, or that cannot be told; the default asks `lstat`.
    ///   - home: the home folder, shown as `~` in the locations the person sees.
    ///   - log: one line per offer made and per answer, with profile names only.
    public init(stores: ProfileStoreMap, contents: any SavedStoreContents, declinesFile: URL?,
                writeDeclines: @escaping @Sendable (Data) throws -> Void = { _ in },
                pathPresence: @escaping @Sendable (String) -> PathPresence = SavedLoginsCarryOver.lstatPresence,
                home: String? = NSHomeDirectory(), log: @escaping @Sendable (String) -> Void = ProfileStorage.unifiedLog) {
        self.stores = stores
        self.contents = contents
        self.declinesFile = declinesFile
        self.writeDeclines = writeDeclines
        self.pathPresence = pathPresence
        self.home = home
        self.log = log
    }

    /// What is at a path, as far as `lstat` can tell.
    public enum PathPresence: Sendable, Equatable {
        /// Something (a folder, a file, a link) is there.
        case present
        /// Nothing is there: `lstat` failed with ENOENT or ENOTDIR.
        case absent
        /// `lstat` failed for another reason (EACCES or EPERM from a parent that cannot be searched or a protected
        /// location, EIO, and so on): the path may still be there.
        case unknown
    }

    /// What is at `path` (a link is not followed).
    public static let lstatPresence: @Sendable (String) -> PathPresence = { path in
        var status = stat()
        guard lstat(path, &status) != 0 else { return .present }
        return SavedLoginsCarryOver.presence(afterLstatFailure: errno)
    }

    /// What `lstat`'s failure with `code` says about the path: only a missing path or a missing folder on the way to it
    /// means nothing is there.
    static func presence(afterLstatFailure code: Int32) -> PathPresence {
        code == ENOENT || code == ENOTDIR ? .absent : .unknown
    }

    // MARK: Detection

    /// Looks for candidates when a session attaches on `profile` (see the type). Returns true when a new offer was made.
    @discardableResult
    func detect(for profile: ResolvedProfile, request: ProfileRequest?) -> Bool {
        guard profile.source == .folder, case .folder(let newKey) = profile.identity, request?.testEphemeral != true else {
            return false
        }
        let newStoreKey = profile.identity.storeKey
        if state.withLock({ $0.offers[newStoreKey] != nil }) { return false }
        let entries = stores.entries()
        if let own = entries[newStoreKey], contents.holdsData(own) { return false }
        let name = Self.comparable(Self.lastComponent(of: newKey))
        guard !name.isEmpty else { return false }
        let declined = declinedDigests()
        var candidates: [SavedLoginsOffer.Candidate] = []
        for (storeKey, store) in entries {
            guard storeKey != newStoreKey, case .folder(let oldKey)? = ProfileIdentity(storeKey: storeKey),
                  Self.comparable(Self.lastComponent(of: oldKey)) == name, store != entries[newStoreKey],
                  isGone(oldKey), !declined.contains(Self.digest(from: storeKey, to: newStoreKey)), contents.holdsData(store)
            else { continue }
            candidates.append(SavedLoginsOffer.Candidate(
                storeKey: storeKey, profile: FolderProfileName.name(forKey: oldKey), folderName: Self.lastComponent(of: oldKey),
                location: location(of: oldKey), store: store))
        }
        guard !candidates.isEmpty else { return false }
        candidates.sort { ($0.location, $0.profile) < ($1.location, $1.profile) }
        let offer = SavedLoginsOffer(storeKey: newStoreKey, profile: profile.name, candidates: candidates, location: location(of: newKey))
        let made = state.withLock { state -> Bool in
            guard state.offers[newStoreKey] == nil else { return false }
            state.offers[newStoreKey] = offer
            return true
        }
        if made {
            log("saved logins: offering profile \(profile.name) the saved logins of \(candidates.count) folder(s) that look moved "
                + "(\(candidates.map(\.profile).joined(separator: ", "))); waiting for the person's answer in Offstage's Settings")
        }
        return made
    }

    /// Whether nothing is at the folder's path now, on a volume that is mounted. A path that cannot be examined, or whose
    /// volume cannot, is not gone.
    private func isGone(_ key: String) -> Bool {
        guard pathPresence(key) == .absent else { return false }
        let parts = key.split(separator: "/", omittingEmptySubsequences: true)
        if parts.count >= 2, parts[0].lowercased() == "volumes", pathPresence("/\(parts[0])/\(parts[1])") != .present {
            return false
        }
        return true
    }

    /// The key with the home folder as `~`, for the person's eyes.
    private func location(of key: String) -> String {
        guard let home, !home.isEmpty else { return key }
        let foldedHome = home.folding(options: [.caseInsensitive], locale: nil).precomposedStringWithCanonicalMapping
        for prefix in [home, foldedHome] where key == prefix || key.hasPrefix(prefix + "/") {
            return "~" + key.dropFirst(prefix.count)
        }
        return key
    }

    static func lastComponent(of key: String) -> String {
        key.split(separator: "/").last.map(String.init) ?? ""
    }

    /// A last component as two volumes would compare it: NFC, case folded.
    static func comparable(_ component: String) -> String {
        component.precomposedStringWithCanonicalMapping.folding(options: [.caseInsensitive], locale: nil).precomposedStringWithCanonicalMapping
    }

    // MARK: Reading the offers

    /// The pending offer for a profile identity (`storeKey`), if any.
    public func offer(for storeKey: String) -> SavedLoginsOffer? {
        state.withLock { $0.offers[storeKey] }
    }

    /// Every pending offer, by the new identity's store key.
    public func offers() -> [String: SavedLoginsOffer] {
        state.withLock { $0.offers }
    }

    /// True the first time a session is told that an offer waits for its profile, while that offer is pending.
    func tell(_ claudeSessionID: String, about storeKey: String) -> Bool {
        state.withLock { state in
            guard state.offers[storeKey] != nil else { return false }
            return state.told[storeKey, default: []].insert(claudeSessionID).inserted
        }
    }

    /// The candidate named `profile` of the offer for `storeKey`, when it is still one: the old path is still gone and the
    /// old identity still maps to the offered store. A candidate that no longer is one leaves the offer.
    func currentCandidate(_ profile: String, of storeKey: String) -> SavedLoginsOffer.Candidate? {
        guard let candidate = offer(for: storeKey)?.candidates.first(where: { $0.profile == profile }) else { return nil }
        guard case .folder(let oldKey)? = ProfileIdentity(storeKey: candidate.storeKey), isGone(oldKey),
              stores.existingStoreID(for: candidate.storeKey) == candidate.store else {
            removeCandidate(candidate.storeKey, from: storeKey)
            return nil
        }
        return candidate
    }

    /// Takes the offer for `storeKey` away after its logins were carried over, and the candidate from every other offer:
    /// its old identity no longer has a store.
    func carried(_ candidate: SavedLoginsOffer.Candidate, to storeKey: String) {
        state.withLock { state in
            state.offers[storeKey] = nil
            state.told[storeKey] = nil
            for key in Array(state.offers.keys) { Self.remove(candidate.storeKey, from: key, in: &state) }
        }
    }

    /// Remembers that the person declined carrying `candidate` over to `storeKey`, and takes it out of the offer. Returns
    /// the file's failure when the decline could only be kept in memory.
    func decline(_ candidate: SavedLoginsOffer.Candidate, for storeKey: String) -> String? {
        let digest = Self.digest(from: candidate.storeKey, to: storeKey)
        let failure = remember(digest)
        state.withLock { state in
            if failure != nil { state.declinedHere.insert(digest) }
            Self.remove(candidate.storeKey, from: storeKey, in: &state)
        }
        return failure
    }

    private func removeCandidate(_ candidateKey: String, from storeKey: String) {
        state.withLock { Self.remove(candidateKey, from: storeKey, in: &$0) }
    }

    private static func remove(_ candidateKey: String, from storeKey: String, in state: inout State) {
        guard var offer = state.offers[storeKey] else { return }
        offer.candidates.removeAll { $0.storeKey == candidateKey }
        if offer.candidates.isEmpty {
            state.offers[storeKey] = nil
            state.told[storeKey] = nil
        } else {
            state.offers[storeKey] = offer
        }
    }

    // MARK: The declines file

    /// The digest a declined pair is kept by: no path can be read back from it.
    static func digest(from oldStoreKey: String, to newStoreKey: String) -> String {
        SHA256.hash(data: Data("offstage carry-over\n\(oldStoreKey)\n\(newStoreKey)".utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// The declined pairs' digests: the file's (none when it is missing or cannot be used) and the ones kept in memory.
    private func declinedDigests() -> Set<String> {
        let here = state.withLock { $0.declinedHere }
        guard let declinesFile, let read = try? Self.readDeclines(declinesFile) else { return here }
        return here.union(read.digests)
    }

    /// Adds a digest to the file, keeping its other keys; the failure's words (no path) when it cannot.
    private func remember(_ digest: String) -> String? {
        guard let declinesFile else { return "Offstage has no state folder" }
        let contents: DeclinesContents
        do {
            contents = try Self.readDeclines(declinesFile)
        } catch {
            return "\(Self.declinesFileName) cannot be used: \(error.reason)"
        }
        guard !contents.digests.contains(digest) else { return nil }
        var top = contents.others
        top["version"] = 1
        top["declined"] = (contents.digests.union([digest])).sorted()
        do {
            let data = try JSONSerialization.data(withJSONObject: top, options: [.sortedKeys, .prettyPrinted])
            try writeDeclines(data + Data("\n".utf8))
            return nil
        } catch {
            return "\(Self.declinesFileName) could not be written: \(ProfileStoreMap.errnoWords(of: error))"
        }
    }

    struct DeclinesContents {
        var digests: Set<String> = []
        var others: [String: Any] = [:]
    }

    struct DeclinesFailure: Error {
        var reason: String
    }

    static func readDeclines(_ file: URL) throws(DeclinesFailure) -> DeclinesContents {
        var status = stat()
        guard stat(file.path, &status) == 0 else {
            if errno == ENOENT { return DeclinesContents() }
            throw DeclinesFailure(reason: "it cannot be read (\(String(cString: strerror(errno))))")
        }
        guard status.st_size <= maximumDeclinesBytes else { throw DeclinesFailure(reason: "it is larger than 1024 KiB") }
        guard let data = FileManager.default.contents(atPath: file.path),
              let top = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw DeclinesFailure(reason: "it is not a JSON object")
        }
        guard let version = top["version"] as? NSNumber, CFGetTypeID(version) == CFNumberGetTypeID(), version == 1 else {
            throw DeclinesFailure(reason: "its \"version\" is not 1")
        }
        guard let declined = top["declined"] as? [String] else { throw DeclinesFailure(reason: "it has no \"declined\" list") }
        return DeclinesContents(digests: Set(declined), others: top.filter { $0.key != "version" && $0.key != "declined" })
    }
}
