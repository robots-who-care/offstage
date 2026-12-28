import Darwin
import Foundation
import Security

/// Code-signing facts read with public Security APIs: the identifier and cdhash of the running
/// process and of code on disk, for the peer checks of builds that have no team to pin.
public enum CodeSignature {
    /// What a signature declares.
    public struct Identity: Equatable, Sendable {
        public var identifier: String
        /// The code directory hash, as `codesign -dvvv` prints `CDHash=`: 40 lowercase hex digits.
        public var cdhash: String
        public var team: String?

        public init(identifier: String, cdhash: String, team: String? = nil) {
            self.identifier = identifier
            self.cdhash = cdhash
            self.team = team
        }
    }

    /// Why a signature could not be read or did not check out. Short and free of paths, so it can go to any log.
    public struct Failure: Error, Equatable, Sendable, CustomStringConvertible {
        public var description: String
        public init(_ description: String) { self.description = description }
    }

    /// How much of a bundle `identity(ofCodeAt:requiring:)` checks: the signature's structure and the
    /// requirement, not the executable's pages or the resources (`kSecCSBasicValidateOnly`). A pin is on
    /// the code directory, whose hash the kernel enforces page by page when the code runs, so hashing every
    /// page here adds nothing to it. Measured on the 26 MB app in fresh processes: 4 to 10 ms basic, 14 to
    /// 19 ms with the executable's pages, about the same again with the resources.
    public static let pinValidation = SecCSFlags(rawValue: kSecCSBasicValidateOnly)

    /// `text` as a cdhash for the requirement language (`cdhash H"..."`): trimmed and lowercased, exactly 40
    /// hex digits (the 20 bytes macOS records, SHA-256 truncated). Nil for anything else, which the
    /// requirement language would refuse or never match.
    public static func normalizedCDHash(_ text: String) -> String? {
        let candidate = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard candidate.utf8.count == 40,
              candidate.utf8.allSatisfy({ (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }) else { return nil }
        return candidate
    }

    /// The running process's signature, read from its code on disk.
    public static func ownIdentity() -> Result<Identity, Failure> {
        var code: SecCode?
        let status = SecCodeCopySelf([], &code)
        guard status == errSecSuccess, let code else { return .failure(failure("cannot get this process's code", status)) }
        var staticCode: SecStaticCode?
        let copied = SecCodeCopyStaticCode(code, [], &staticCode)
        guard copied == errSecSuccess, let staticCode else {
            return .failure(failure("cannot get this process's code on disk", copied))
        }
        return identity(of: staticCode)
    }

    /// The signature of the code at `url`, a bundle or a Mach-O executable. With `requirement`, the code
    /// must first pass `SecStaticCodeCheckValidity` against it with `pinValidation`.
    public static func identity(ofCodeAt url: URL, requiring requirement: String? = nil) -> Result<Identity, Failure> {
        var code: SecStaticCode?
        let created = SecStaticCodeCreateWithPath(url as CFURL, [], &code)
        guard created == errSecSuccess, let code else { return .failure(failure("cannot open the code", created)) }
        if let requirement {
            var compiled: SecRequirement?
            let parsed = SecRequirementCreateWithString(requirement as CFString, [], &compiled)
            guard parsed == errSecSuccess, let compiled else { return .failure(failure("bad requirement", parsed)) }
            let valid = SecStaticCodeCheckValidity(code, pinValidation, compiled)
            guard valid == errSecSuccess else { return .failure(failure("signature check failed", valid)) }
        }
        return identity(of: code)
    }

    /// The path this process was started from, symbolic links included (resolve with `realpath`).
    public static func ownExecutablePath() -> String? {
        var size: UInt32 = 0
        _ = _NSGetExecutablePath(nil, &size)
        guard size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(size) + 1)
        guard _NSGetExecutablePath(&buffer, &size) == 0 else { return nil }
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// The `.app` bundle whose `Contents/MacOS` holds the executable at `path`, after symbolic links are
    /// resolved (a Homebrew `bin/` link points into the bundle). Nil when there is none or the path does not
    /// exist.
    public static func enclosingAppBundle(ofExecutable path: String) -> URL? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        let executable = URL(fileURLWithPath: String(cString: resolved))
        let macOS = executable.deletingLastPathComponent()
        let contents = macOS.deletingLastPathComponent()
        let bundle = contents.deletingLastPathComponent()
        guard macOS.lastPathComponent == "MacOS", contents.lastPathComponent == "Contents",
              bundle.pathExtension == "app" else { return nil }
        return bundle
    }

    private static func identity(of code: SecStaticCode) -> Result<Identity, Failure> {
        var information: CFDictionary?
        let status = SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information)
        guard status == errSecSuccess, let dictionary = information as? [String: Any] else {
            return .failure(failure("cannot read the signature", status))
        }
        guard let identifier = dictionary[kSecCodeInfoIdentifier as String] as? String else {
            return .failure(Failure("the code is not signed"))
        }
        guard let unique = dictionary[kSecCodeInfoUnique as String] as? Data,
              let cdhash = normalizedCDHash(unique.map { String(format: "%02x", $0) }.joined()) else {
            return .failure(Failure("the signature has no 20-byte code directory hash"))
        }
        return .success(Identity(identifier: identifier, cdhash: cdhash, team: dictionary[kSecCodeInfoTeamIdentifier as String] as? String))
    }

    private static func failure(_ what: String, _ status: OSStatus) -> Failure {
        let message = SecCopyErrorMessageString(status, nil) as String? ?? "OSStatus \(status)"
        return Failure("\(what): \(message) (\(status))")
    }
}
