import Foundation
import OffstageEngine
import SPIGuard
import WebKit
import WebKitEngine

extension Probe {
    /// `cookies [--domain D]`: the session store's cookies by name, never their values.
    func cookies(_ arguments: ProbeArguments) async throws -> [String: Any] {
        let session = try session(arguments)
        let state = try await session.engine.exportState(of: session.sessionID)
        let domain = arguments.string("domain")
        let now = Date()
        let rows: [[String: Any]] = state.cookies
            .filter { domain == nil || $0.domain.contains(domain ?? "") }
            .sorted { ($0.domain, $0.name) < ($1.domain, $1.name) }
            .map { cookie in
                [
                    "name": cookie.name, "domain": cookie.domain, "path": cookie.path,
                    "sessionOnly": cookie.expires == nil, "expires": cookie.expires as Any,
                    "expiresInDays": cookie.expires.map { ($0.timeIntervalSince(now) / 86_400).rounded(toPlaces: 2) } as Any,
                    "httpOnly": cookie.isHTTPOnly, "secure": cookie.isSecure, "sameSite": cookie.sameSite as Any,
                    "valueLength": cookie.value.count,
                ]
            }
        return ["store": session.store.description, "count": rows.count, "cookies": rows]
    }

    /// The spike stores: which exist on disk for this executable and which sessions use them.
    func stores() async -> [String: Any] {
        let onDisk: Unchecked<[UUID]>? = try? await awaitCallback("data store list", timeout: .seconds(5)) { done in
            WKWebsiteDataStore.fetchAllDataStoreIdentifiers { identifiers in done(Unchecked(identifiers)) }
        }
        let existing = Set(onDisk?.value ?? [])
        let rows: [[String: Any]] = StoreCatalog.entries.map { entry in
            ["name": entry.name, "identifier": entry.identifier.uuidString, "purpose": entry.purpose,
             "onDisk": existing.contains(entry.identifier),
             "usedBy": sessions.values.filter { $0.store == .persistent(entry) }.map(\.name).sorted()]
        }
        let foreign = existing.subtracting(StoreCatalog.entries.map(\.identifier)).count
        return ["stores": rows, "otherStoresOnDisk": foreign]
    }

    /// `delete-store --store NAME|all`: removes spike stores, never any other. WebKit refuses
    /// a store that is still in use.
    func deleteStore(_ arguments: ProbeArguments) async throws -> [String: Any] {
        let name = try arguments.required("store")
        let entries = name == "all" ? StoreCatalog.entries : [try StoreCatalog.entry(named: name)]
        var results: [String: Any] = [:]
        for entry in entries {
            let users = sessions.values.filter { $0.store == .persistent(entry) }.map(\.name)
            guard users.isEmpty else {
                results[entry.name] = "skipped: open in \(users.sorted().joined(separator: ", "))"
                continue
            }
            results[entry.name] = await remove(entry)
        }
        return ["deleted": results]
    }

    private func remove(_ entry: StoreCatalog.Entry) async -> String {
        do {
            try await PersistentStoreRemoval.remove(profile: entry.identifier)
            return "removed"
        } catch {
            return "failed: \(error)"
        }
    }
}
