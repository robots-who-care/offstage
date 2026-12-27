import Foundation
import OffstageEngine

/// How a probe session keeps its cookies and site data.
enum StoreSlot: Equatable, CustomStringConvertible {
    /// In memory, gone when the session's store is released.
    case ephemeral
    /// One of the spike stores in `StoreCatalog`.
    case persistent(StoreCatalog.Entry)

    var storage: SessionOptions.Storage {
        switch self {
        case .ephemeral: .ephemeral
        case .persistent(let entry): .persistent(profile: entry.identifier)
        }
    }

    var description: String {
        switch self {
        case .ephemeral: "ephemeral"
        case .persistent(let entry): entry.name
        }
    }
}

/// The spike-only persistent stores. Their identifiers are fixed, so a later probe run reopens
/// the same profile and `delete-store` removes exactly these and nothing else. The probe runs
/// unbundled, so WebKit files them apart from the app's own stores; the `stores` command says
/// which exist. Every identifier starts 5917E000 ("spike").
enum StoreCatalog {
    struct Entry: Equatable {
        let name: String
        let identifier: UUID
        let purpose: String
    }

    static let entries: [Entry] = [
        entry("local-a", "0000000000A1", "spike 7 local fixture: profile A, shared by two sessions"),
        entry("local-b", "0000000000B1", "spike 7 local fixture: profile B, the isolation control"),
        entry("github", "000000000301", "spikes 3 and 7: GitHub, real account (config a)"),
        entry("unifi", "000000000302", "spikes 3 and 7: UniFi cloud, real account (config a)"),
        entry("azure", "000000000303", "spikes 3 and 7: Azure Portal, real account (config a)"),
        entry("itp", "000000000701", "spike 7: the multi-day ITP observation"),
        entry("cookie-loss-a", "000000000711", "spike 7: just-set cookie loss matrix (ofs-1t4.22), store A"),
        entry("cookie-loss-b", "000000000712", "spike 7: just-set cookie loss matrix (ofs-1t4.22), store B"),
    ]

    /// `ephemeral`, or the catalog entry called `name`.
    static func slot(named name: String) throws(ProbeError) -> StoreSlot {
        if name == "ephemeral" { return .ephemeral }
        return .persistent(try entry(named: name))
    }

    static func entry(named name: String) throws(ProbeError) -> Entry {
        guard let entry = entries.first(where: { $0.name == name }) else {
            throw .notFound("no spike store '\(name)'; use ephemeral or one of \(entries.map(\.name).joined(separator: ", "))")
        }
        return entry
    }

    private static func entry(_ name: String, _ suffix: String, _ purpose: String) -> Entry {
        guard let identifier = UUID(uuidString: "5917E000-0000-4000-8000-\(suffix)") else {
            preconditionFailure("malformed spike store identifier suffix \(suffix)")
        }
        return Entry(name: name, identifier: identifier, purpose: purpose)
    }
}
