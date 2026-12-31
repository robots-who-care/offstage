import Foundation

/// The two requirements the app's listener sets, built from what the app can pin.
///
/// With a team: today's team requirement over the helper's and the app's identifiers, and over the
/// helper's alone for full access. Without one (ad hoc), from the app bundle:
///
/// - the helper by identifier and the cdhash `scripts/bundle.zsh` recorded in
///   `Contents/Resources/helper-signature.json` (inside the app's seal), after checking that the record
///   names the helper's identifier and matches the static cdhash of the bundled
///   `Contents/MacOS/offstage-mcp`;
/// - the app's own executable as a client (`Offstage --check-launch`) by identifier and the running app's
///   own cdhash.
///
/// Anything missing, malformed or mismatched leaves that peer pinned by identifier only, so the user is
/// never stranded, and is reported in `problems` for the app to log as an error. A process not running
/// from an app bundle (`swift run`, tests) stays weak, as before, with no problem reported.
///
/// `ownApp` is the app's own clause alone (ofs-y16): launchd's copy gives a peer that meets it `ping` and the hand-over
/// of a person's launch, nothing else, and a copy a person started checks launchd's copy against it before it hands
/// over.
public struct AppPeerRequirements: Equatable, Sendable {
    /// Admits a connection at all: the helper, or the app's own executable as a client.
    public let peer: PeerRequirement
    /// Narrows an admitted peer to the helper, which alone gets the MCP traffic, status and session events.
    public let fullAccess: PeerRequirement
    /// Narrows an admitted peer to the app's own identity, which may only ping and hand over a person's launch.
    public let ownApp: PeerRequirement
    /// Why a hash could not be pinned on a bundled build without a team. Empty when everything was pinned,
    /// when the build has a team, and when the process is not running from an app bundle.
    public let problems: [String]

    /// Where the pins come from. Tests replace each part; `runningApp()` is the real one.
    public struct Sources: Sendable {
        /// The running executable's Team ID; nil for ad hoc.
        public var team: String?
        /// The `.app` bundle the process runs from; nil when it is not running from one.
        public var bundleURL: URL?
        /// The running app's own signature.
        public var ownIdentity: @Sendable () -> Result<CodeSignature.Identity, CodeSignature.Failure>
        /// The signature of the code at a path (the bundled helper).
        public var codeIdentity: @Sendable (URL) -> Result<CodeSignature.Identity, CodeSignature.Failure>

        public init(
            team: String?, bundleURL: URL?,
            ownIdentity: @escaping @Sendable () -> Result<CodeSignature.Identity, CodeSignature.Failure>,
            codeIdentity: @escaping @Sendable (URL) -> Result<CodeSignature.Identity, CodeSignature.Failure>
        ) {
            self.team = team
            self.bundleURL = bundleURL
            self.ownIdentity = ownIdentity
            self.codeIdentity = codeIdentity
        }

        /// The running process: its team, `Bundle.main` when that is an `.app`, and the Security framework.
        public static func runningApp(bundle: Bundle = .main) -> Sources {
            Sources(
                team: PeerRequirement.ownTeamIdentifier(),
                bundleURL: bundle.bundleURL.pathExtension == "app" ? bundle.bundleURL : nil,
                ownIdentity: { CodeSignature.ownIdentity() },
                codeIdentity: { CodeSignature.identity(ofCodeAt: $0, requiring: "identifier \"\(OffstageIdentity.helperIdentifier)\"") })
        }
    }

    /// The record's path inside a bundle.
    public static let helperSignaturePath = "Contents/Resources/helper-signature.json"

    /// The requirements for the running app.
    public static func forRunningApp() -> AppPeerRequirements {
        make(from: .runningApp())
    }

    public static func make(from sources: Sources) -> AppPeerRequirements {
        let helper = OffstageIdentity.helperIdentifier
        let app = OffstageIdentity.bundleIdentifier
        if let team = sources.team {
            return AppPeerRequirements(
                peer: PeerRequirement(team: team, identifiers: [helper, app]),
                fullAccess: PeerRequirement(team: team, identifiers: [helper]),
                ownApp: PeerRequirement(team: team, identifiers: [app]), problems: [])
        }
        guard let bundleURL = sources.bundleURL else {
            let reason = "not running from an app bundle, so there is no recorded helper code hash"
            return AppPeerRequirements(
                peer: PeerRequirement(team: nil, peers: [.init(identifier: helper), .init(identifier: app)], reason: reason),
                fullAccess: PeerRequirement(team: nil, peers: [.init(identifier: helper)], reason: reason),
                ownApp: PeerRequirement(team: nil, peers: [.init(identifier: app)],
                                        reason: "not running from an app bundle, so the app's own code hash is not pinned"),
                problems: [])
        }
        var problems: [String] = []
        var helperHash: String?
        switch pinnedHelperHash(in: bundleURL, codeIdentity: sources.codeIdentity) {
        case .success(let cdhash): helperHash = cdhash
        case .failure(let failure): problems.append("helper not pinned: \(failure)")
        }
        var ownHash: String?
        switch sources.ownIdentity() {
        case .success(let identity) where identity.identifier == app: ownHash = identity.cdhash
        case .success(let identity): problems.append("own client not pinned: this app is signed as \(identity.identifier), not \(app)")
        case .failure(let failure): problems.append("own client not pinned: \(failure)")
        }
        let reason = problems.isEmpty ? nil : problems.joined(separator: "; ")
        let helperPeer = PeerRequirement.Peer(identifier: helper, cdhash: helperHash)
        let appPeer = PeerRequirement.Peer(identifier: app, cdhash: ownHash)
        return AppPeerRequirements(
            peer: PeerRequirement(team: nil, peers: [helperPeer, appPeer], reason: reason),
            fullAccess: PeerRequirement(team: nil, peers: [helperPeer], reason: reason),
            ownApp: PeerRequirement(team: nil, peers: [appPeer], reason: reason), problems: problems)
    }

    /// The helper's recorded cdhash, once it is well formed, names the helper's identifier, and matches the
    /// bundled helper binary.
    static func pinnedHelperHash(
        in bundleURL: URL, codeIdentity: (URL) -> Result<CodeSignature.Identity, CodeSignature.Failure>
    ) -> Result<String, CodeSignature.Failure> {
        let recordURL = bundleURL.appendingPathComponent(helperSignaturePath)
        let record: HelperSignatureRecord
        switch HelperSignatureRecord.read(from: recordURL) {
        case .success(let read): record = read
        case .failure(let failure): return .failure(failure)
        }
        guard record.identifier == OffstageIdentity.helperIdentifier else {
            return .failure(.init("helper-signature.json names \(record.identifier), not \(OffstageIdentity.helperIdentifier)"))
        }
        guard let recorded = CodeSignature.normalizedCDHash(record.cdhash) else {
            return .failure(.init("helper-signature.json has a malformed cdhash (\(record.cdhash.prefix(80)))"))
        }
        let helperURL = bundleURL.appendingPathComponent("Contents/MacOS/\(OffstageIdentity.helperExecutableName)")
        switch codeIdentity(helperURL) {
        case .failure(let failure):
            return .failure(.init("the bundled \(OffstageIdentity.helperExecutableName) cannot be checked: \(failure)"))
        case .success(let actual) where actual.identifier != OffstageIdentity.helperIdentifier:
            return .failure(.init("the bundled \(OffstageIdentity.helperExecutableName) is signed as \(actual.identifier)"))
        case .success(let actual) where actual.cdhash != recorded:
            return .failure(.init("the bundled \(OffstageIdentity.helperExecutableName) has cdhash \(actual.cdhash), helper-signature.json records \(recorded)"))
        case .success:
            return .success(recorded)
        }
    }
}

/// `Contents/Resources/helper-signature.json`, written by `scripts/bundle.zsh` from the signed helper:
/// `identifier`, `cdhash`, `team` (null for ad hoc), `signing` and `buildNumber`. Only the first two are read.
public struct HelperSignatureRecord: Decodable, Equatable, Sendable {
    public var identifier: String
    public var cdhash: String

    /// Reads and decodes the record, or says what is wrong with it.
    public static func read(from url: URL) -> Result<HelperSignatureRecord, CodeSignature.Failure> {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return .failure(.init("helper-signature.json is missing from the bundle"))
        }
        guard let data = try? Data(contentsOf: url) else { return .failure(.init("helper-signature.json cannot be read")) }
        guard let record = try? JSONDecoder().decode(HelperSignatureRecord.self, from: data) else {
            return .failure(.init("helper-signature.json is not JSON with string fields identifier and cdhash"))
        }
        return .success(record)
    }
}
