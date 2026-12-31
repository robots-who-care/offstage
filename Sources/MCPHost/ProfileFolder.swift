import CryptoKit
import Darwin
import Foundation

/// A folder as profile selection sees it (ofs-5mq.1): the folder profile's identity and the profile map's keys are
/// both made of these, so one folder spelled two ways is one profile and one map key.
///
/// Measured on this Mac's APFS volume (case-insensitive, the macOS default) on 2026-12-24:
/// - `realpath(3)` resolves symbolic links and `..` physically and drops a trailing slash, and returns the on-disk
///   spelling: `/x/real/proj` gives `/x/Real/Proj`, and a decomposed `É` gives the name as the folder was created.
///   It does not undo the data volume's firmlink: a home folder spelled under `/System/Volumes/Data` stays as given.
/// - `fcntl(F_GETPATH)` on an open descriptor gives the same, and also the spelling without that prefix for the
///   firmlinked one, so it is tried first.
/// - `URL.resolvingSymlinksInPath()` maps `/private/tmp` back to `/tmp` and keeps the case given, so it is not used;
///   `URL.standardized` is purely lexical.
/// - All of these fail for a folder that does not exist, and `pathconf(_PC_CASE_SENSITIVE)` answers 0 (insensitive)
///   for the boot volume and -1 for a missing path.
///
/// So: the longest part of the path that exists is resolved physically, the rest lexically (`.` dropped, `..` pops),
/// and the comparison key is the result in NFC, case-folded unless the deepest existing folder's volume is case-
/// sensitive. A folder that does not exist yet keeps the key it will have once created in any case.
struct CanonicalFolder: Equatable, Sendable {
    /// Absolute, with no trailing slash; the on-disk spelling of every component that exists.
    let path: String
    /// What two spellings of one folder share: `path` in NFC, case-folded where the volume ignores case.
    let key: String

    /// The components of `key`, for prefix matching by whole components.
    var keyComponents: [Substring] { key.split(separator: "/") }

    /// The folder's own name as spelled on disk; empty for `/`.
    var lastComponent: String { path.split(separator: "/").last.map(String.init) ?? "" }

    /// Canonicalizes an absolute path. A relative path is resolved against `base` (an absolute folder) when given,
    /// else refused (nil). `volumeIgnoresCase` answers for the deepest existing folder; tests pass their own to cover
    /// a case-sensitive volume.
    static func canonical(_ path: String, relativeTo base: String? = nil,
                          volumeIgnoresCase: (String) -> Bool = ignoresCase(at:)) -> CanonicalFolder? {
        let absolute: String
        if path.hasPrefix("/") {
            absolute = path
        } else if let base, base.hasPrefix("/"), !path.isEmpty {
            absolute = base + "/" + path
        } else {
            return nil
        }
        let (resolved, existing) = resolve(absolute)
        var key = resolved.precomposedStringWithCanonicalMapping
        if volumeIgnoresCase(existing) {
            key = key.folding(options: [.caseInsensitive], locale: nil).precomposedStringWithCanonicalMapping
        }
        return CanonicalFolder(path: resolved, key: key)
    }

    /// A profile map key: an absolute path, `~`, or `~/...` (expanded with `home`). `~user` and relative keys are
    /// refused (nil), because what they name depends on who reads the file and from where.
    static func mapKey(_ key: String, home: String?) -> CanonicalFolder? {
        if key == "~" || key.hasPrefix("~/") {
            guard let home, home.hasPrefix("/") else { return nil }
            return canonical(home + key.dropFirst())
        }
        guard key.hasPrefix("/") else { return nil }
        return canonical(key)
    }

    // MARK: Resolving

    /// The path with its longest existing prefix resolved physically and the rest lexically; also the deepest
    /// existing folder, whose volume decides case folding.
    private static func resolve(_ absolute: String) -> (path: String, existing: String) {
        let components = absolute.split(separator: "/").map(String.init)
        var count = components.count
        var base = "/"
        while count > 0 {
            if let physical = physicalPath("/" + components[0..<count].joined(separator: "/")) {
                base = physical
                break
            }
            count -= 1
        }
        if count == 0 { base = physicalPath("/") ?? "/" }
        var result = base.split(separator: "/").map(String.init)
        var lexicalParent = false
        for component in components[count...] {
            switch component {
            case ".": continue
            case "..":
                if !result.isEmpty { result.removeLast() }
                lexicalParent = true
            default:
                result.append(component)
            }
        }
        let path = "/" + result.joined(separator: "/")
        // A `..` after a missing folder may lead back into folders that exist; resolve once more (no `..` is left,
        // so this recurses at most once).
        if lexicalParent && count < components.count { return resolve(path) }
        return (path, base)
    }

    /// The folder's own canonical spelling, or nil when nothing exists at `path`.
    private static func physicalPath(_ path: String) -> String? {
        // O_NONBLOCK: a FIFO must not block the open; O_EVTONLY: no read access needed.
        let descriptor = open(path, O_RDONLY | O_EVTONLY | O_NONBLOCK | O_CLOEXEC)
        if descriptor >= 0 {
            defer { close(descriptor) }
            var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            if fcntl(descriptor, F_GETPATH, &buffer) != -1 {
                return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            }
        }
        // A folder that exists but cannot be opened (no permission) still resolves here.
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard let resolved = realpath(path, &buffer) else { return nil }
        return String(cString: resolved)
    }

    /// True unless the volume holding `existing` says it is case-sensitive (an error counts as the macOS default).
    static func ignoresCase(at existing: String) -> Bool {
        pathconf(existing, _PC_CASE_SENSITIVE) != 1
    }
}

/// The name of a folder's own profile: the folder's name made readable, `~`, and 12 hex digits of the SHA-256 of the
/// folder's key, e.g. `offstage~3f9a2c1d5e6b`.
///
/// - **Never a name a person can give:** `~` is outside `ProfileName`'s alphabet, so `--profile`, `OFFSTAGE_PROFILE`
///   or the map can never name a folder's profile, and no folder profile can land on a named one.
/// - **Two folders with one name differ:** the hash covers the whole canonical key, so `~/a/site` and `~/b/site` get
///   `site~<one>` and `site~<other>`. 48 bits make a clash between two same-named folders about a 2^-48 chance per
///   pair; still, the name is for people to read, not a key: per-profile state (stores, policies, the sharing notice)
///   is keyed by `ProfileIdentity` (`storeKey`), which holds the whole folder key.
/// - **Stable:** the same folder gives the same name in every run and from every spelling (symlink, `..`, trailing
///   slash, case on a case-insensitive volume).
/// - **No path inside:** only the last component, folded to lowercase ASCII, is readable; the rest is the hash.
enum FolderProfileName {
    /// How many characters of the folder's name are kept.
    static let readableLength = 40
    /// The separator a person's profile name can never contain.
    static let separator: Character = "~"
    /// How many hex digits of the key's SHA-256 the name carries (48 bits). With `readableLength` and the separator,
    /// a name is at most 53 characters.
    static let digestLength = 12

    static func name(for folder: CanonicalFolder) -> String {
        name(forKey: folder.key, lastComponent: folder.lastComponent)
    }

    /// The name from a folder's key alone (a store key's folder part): its last component reads the same as the on-disk
    /// spelling's, since `readable` folds case and accents away.
    static func name(forKey key: String, lastComponent: String? = nil) -> String {
        readable(lastComponent ?? key.split(separator: "/").last.map(String.init) ?? "") + String(separator) + digest(of: key)
    }

    /// The folder's name in lowercase ASCII letters, digits, `.`, `_` and `-` (accents and width folded away, other
    /// runs of characters as one `-`), at most `readableLength` characters; `folder` when nothing is left.
    static func readable(_ component: String) -> String {
        let folded = component.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: nil)
        var text = ""
        var lastWasDash = false
        for scalar in folded.unicodeScalars {
            if ("a"..."z").contains(scalar) || ("0"..."9").contains(scalar) || scalar == "." || scalar == "_" {
                text.unicodeScalars.append(scalar)
                lastWasDash = false
            } else if !lastWasDash {
                text.append("-")
                lastWasDash = true
            }
        }
        text = trimmed(text)
        if text.count > readableLength { text = trimmed(String(text.prefix(readableLength))) }
        return text.isEmpty ? "folder" : text
    }

    /// The first `digestLength / 2` bytes of the key's SHA-256, as `digestLength` lowercase hex digits.
    static func digest(of key: String) -> String {
        SHA256.hash(data: Data(key.utf8)).prefix(digestLength / 2).map { String(format: "%02x", $0) }.joined()
    }

    private static func trimmed(_ text: String) -> String {
        let edge: Set<Character> = ["-", ".", "_"]
        return String(text.drop { edge.contains($0) }.reversed().drop { edge.contains($0) }.reversed())
    }
}

extension CanonicalFolder {
    /// This folder's own profile name (`FolderProfileName`).
    var folderProfileName: String { FolderProfileName.name(for: self) }
}
