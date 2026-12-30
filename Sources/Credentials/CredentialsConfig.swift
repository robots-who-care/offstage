import Foundation

/// The credentials configuration: `credentials.json` in Offstage's state folder
/// (`~/Library/Application Support/Offstage/credentials.json`). The Settings window writes it (General, Passwords;
/// ofs-o8t), keeping every key it does not change; a person may still edit it by hand.
///
/// ```json
/// {"version": 1, "providers": {"<provider name>": {...}}}
/// ```
///
/// Each provider reads its own section under `providers`, keyed by its `CredentialProvider.name`; this module reads
/// only the envelope. `version` must be 1. Other top-level keys are ignored, so later versions can add settings beside
/// `providers`. The file is read again on every use (it is small, and a change needs no relaunch); it is not a secret
/// (an account name is personal, though, so problems never quote values).
public struct CredentialsConfigFile: Sendable {
    /// The file's name in the state folder.
    public static let fileName = "credentials.json"
    /// The largest file read; a bigger one is malformed.
    public static let maximumBytes = 64 * 1024

    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    /// The file in a state folder.
    public init(stateFolder: URL) {
        self.init(url: stateFolder.appending(path: Self.fileName))
    }

    /// What reading a provider's section gave.
    public enum Lookup: Equatable, Sendable {
        /// There is no file.
        case missingFile
        /// The file has no section for the provider.
        case missingSection
        /// The file cannot be used; the reason is Offstage's text, without the file's path or any value.
        case malformed(String)
        /// The provider's section, as JSON, for the provider to decode.
        case section(Data)
    }

    /// What reading the whole file gave: for the section lookup, and for a writer that must keep what it does not change.
    public enum Contents: Equatable, Sendable {
        /// There is no file.
        case missingFile
        /// The file is there and cannot be used as it is; the reason is Offstage's text, without the path or any value.
        case unusable(String)
        /// The file's bytes, at most `maximumBytes`.
        case data(Data)
    }

    /// Reads the whole file.
    public func contents() -> Contents {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            if let size = attributes[.size] as? Int, size > Self.maximumBytes {
                return .unusable("it is larger than \(Self.maximumBytes) bytes")
            }
            return .data(try Data(contentsOf: url))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return .missingFile
        } catch {
            if !FileManager.default.fileExists(atPath: url.path) { return .missingFile }
            return .unusable("it cannot be read (\((error as NSError).localizedDescription))")
        }
    }

    /// Reads the file and returns the named provider's section.
    public func section(for provider: String) -> Lookup {
        switch contents() {
        case .missingFile: .missingFile
        case .unusable(let reason): .malformed(reason)
        case .data(let data): Self.section(for: provider, in: data)
        }
    }

    /// The named provider's section of a file's bytes.
    public static func section(for provider: String, in data: Data) -> Lookup {
        guard data.count <= maximumBytes else { return .malformed("it is larger than \(maximumBytes) bytes") }
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data)
        } catch {
            return .malformed("it is not valid JSON")
        }
        guard let top = object as? [String: Any] else { return .malformed("its top level is not a JSON object") }
        guard let version = top["version"] as? NSNumber, CFGetTypeID(version) == CFNumberGetTypeID(), version == 1 else {
            return .malformed("its \"version\" is not 1")
        }
        guard let providersValue = top["providers"] else { return .missingSection }
        guard let providers = providersValue as? [String: Any] else { return .malformed("its \"providers\" is not an object") }
        guard let section = providers[provider] else { return .missingSection }
        guard section is [String: Any],
              let encoded = try? JSONSerialization.data(withJSONObject: section, options: [.sortedKeys]) else {
            return .malformed("its \"providers\".\"\(provider)\" is not an object")
        }
        return .section(encoded)
    }
}
