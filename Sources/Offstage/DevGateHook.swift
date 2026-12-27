import Foundation
import HostShell
import OffstageIdentity
import Security
import SPIGuard

/// Runs the input gate's cases inside this app, for `harness/gate.zsh --bundle` (ofs-faf.21).
///
/// The question it answers is whether trusted SPI input in hidden views still works when the code
/// runs as the signed, launchd-started agent. The gate's own sources are built into a dylib
/// (`harness/gate/build.zsh --dylib`), signed by the same team, and loaded here on request.
/// The request arrives as a helper command, so it passes the Mach service's peer check first, and
/// it is refused unless `DevHooks` says the app is Apple Development signed.
///
/// The dylib is also checked before it is opened: an absolute path to a regular file the current
/// user owns and nobody else can write, signed by this app's own team.
///
/// Since ofs-vhe.21 each run also gets a `DevGateProduct`: the app's own engine, made for the run, whose
/// sessions, tabs and input the gate's product cells drive (`harness/gate.zsh --target app`). It is
/// released when the run ends. Since ofs-5uz.1 the run holds an `.agentAction` attribution scope from start to finish,
/// as a tool call will: the 10 ms active sampler then runs for the whole run and counts any moment the app looks active
/// outside an injection span (`active_outside_injection`). The NSEvent cells (ofs-5uz.3) are the product's own route
/// through the product link, so the gate needs no other way in.
@MainActor
final class DevGateHook {
    /// What `dev-gate-run=` carries: the dylib, the gate's own command-line flags, and the private
    /// symbols the run's engine treats as missing (`OFFSTAGE_SPI_DISABLE` on the gate's side, for the red
    /// proof; this run's engine only, never the process-wide registry or the app's launch environment).
    struct Request: Codable, Equatable {
        let dylib: String
        let arguments: [String]
        var spiDisable: [String]? = nil
    }

    enum Refusal: Error, Equatable, CustomStringConvertible {
        case notAbsolutePath(String)
        case notRegularFile(String)
        case unsafeOwnerOrMode(String)
        case noTeam
        case notSignedByOurTeam(String)

        var description: String {
            switch self {
            case .notAbsolutePath(let path): "the dylib path must be absolute: \(path)"
            case .notRegularFile(let path): "the dylib must be a regular file, not a link or a folder: \(path)"
            case .unsafeOwnerOrMode(let path): "the dylib must belong to the current user and be writable by no one else: \(path)"
            case .noTeam: "this app has no signing team to compare the dylib with"
            case .notSignedByOurTeam(let path): "the dylib is not signed by this app's team: \(path)"
            }
        }
    }

    enum State: Equatable {
        case idle
        case running
        case finished(failure: String?)

        var json: [String: Any] {
            switch self {
            case .idle: ["state": "idle"]
            case .running: ["state": "running"]
            case .finished(let failure): ["state": "finished", "failure": failure ?? NSNull()]
            }
        }
    }

    private(set) var state = State.idle
    /// The product link of the run in progress; nil between runs.
    private var product: DevGateProduct?

    /// The attribution scopes the run holds `.agentAction` open in; nil between runs.
    private var heldScopes: AttributionScopes?

    /// Starts a run. Returns the reply JSON: `started`, or `error`. `scopes` are the app's counters' scopes: the run
    /// holds `.agentAction` open in them until it finishes.
    func start(requestJSON: String, scopes: AttributionScopes? = nil) -> String {
        guard state != .running else { return Self.encode(["error": "a gate run is already in progress"]) }
        do {
            let request = try JSONDecoder().decode(Request.self, from: Data(requestJSON.utf8))
            try Self.validate(dylibPath: request.dylib, team: PeerRequirement.ownTeamIdentifier())
            let arguments = String(decoding: try JSONEncoder().encode(request.arguments), as: UTF8.self)
            state = .running
            let product = DevGateProduct(spiDisable: request.spiDisable ?? [])
            self.product = product
            holdAgentAction(in: scopes)
            try DevGateLoader.start(dylibPath: request.dylib, argumentsJSON: arguments, product: product.link) { [weak self] failure in
                self?.state = .finished(failure: failure)
                self?.product = nil
                self?.holdAgentAction(in: nil)
            }
            return Self.encode(["started": true, "pid": Int(getpid())])
        } catch {
            if state == .running { state = .idle }
            product = nil
            holdAgentAction(in: nil)
            return Self.encode(["error": "\(error)"])
        }
    }

    /// Opens `.agentAction` in `scopes`, or closes the one the run holds when `scopes` is nil.
    private func holdAgentAction(in scopes: AttributionScopes?) {
        heldScopes?.leave(.agentAction)
        heldScopes = scopes
        scopes?.enter(.agentAction)
    }

    func statusJSON() -> String {
        Self.encode(state.json)
    }

    // MARK: Checking the dylib

    /// Throws the reason the dylib may not be loaded.
    static func validate(dylibPath: String, team: String?) throws {
        guard dylibPath.hasPrefix("/") else { throw Refusal.notAbsolutePath(dylibPath) }
        var info = stat()
        guard lstat(dylibPath, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            throw Refusal.notRegularFile(dylibPath)
        }
        guard info.st_uid == getuid(), info.st_mode & (S_IWGRP | S_IWOTH) == 0 else {
            throw Refusal.unsafeOwnerOrMode(dylibPath)
        }
        guard let team else { throw Refusal.noTeam }
        guard isSigned(path: dylibPath, byTeam: team) else { throw Refusal.notSignedByOurTeam(dylibPath) }
    }

    private static func isSigned(path: String, byTeam team: String) -> Bool {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code) == errSecSuccess, let code else {
            return false
        }
        let text = "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\""
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess, let requirement else {
            return false
        }
        return SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSCheckAllArchitectures), requirement) == errSecSuccess
    }

    private static func encode(_ value: [String: Any]) -> String {
        let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])
        return data.map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }
}
